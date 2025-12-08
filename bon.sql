drop table if exists audit_log cascade;
create table customers (
                           customer_id       integer primary key,
                           email             text not null,
                           phone             text,
                           registration_date date not null,
                           iin               char(12) not null
                               unique
                               check (iin ~ '^[0-9]{12}$')
);
create table accounts(
    account_id serial primary key ,
    customer_id int not null references customers(customer_id),
    account_number  text not null ,
    currency char(3) not null,
    balance numeric(18,2) not null default 0,
    daily_limit_kzt numeric(18,2) not null default 1_000_000,
    status text not null default 'active'
                     check(status in('active','blocked','frozen','closed')),
    created_at timestamptz not null default now ()
);
create table transactions(
    txn_id bigserial primary key ,
    from_account_id int references accounts(account_id),
    to_account_id int references accounts(account_id),
    amount numeric(18,2) not null,
    currency char(3) not null,
    amount_kzt numeric(18,2) not null,
    txn_type text not null,
    description text,
    status text not null default 'completed'
                         check(status in('pending','completed','failed','reversed')),
    error_code text,
    created_at timestamptz not null default now(),
    related_txn_id bigint
);
create table exchange_rates(
    rate_id bigserial primary key ,
    from_currency char(3) not null,
    to_currency char(3) not null,
    rate numeric(18,2) not null,
    valid_from timestamptz not null default now()
);

create table audit_log(
    log_id bigserial primary key ,
    log_time timestamptz not null default now(),
    actor text,
    operation text,
    details jsonb
);
--task1
create procedure process_fund_transfer(
    p_from_account_number text,
    p_to_account_number text,
    p_amount numeric,
    p_currency char(3),
    p_description text default null
)
language plpgsql
as $$
declare
    v_from_acc accounts%rowtype;
    v_to_acc accounts%rowtype;
    v_from_customer   customers%rowtype;
    v_to_customer     customers%rowtype;

    v_amount_from_curr   numeric(18,2);
    v_amount_kzt         numeric(18,2);
    v_today_used_kzt     numeric(18,2);
    v_new_total_kzt      numeric(18,2);

    v_txn_id   bigint;
begin
    perform pg_advisory_xact_lock(hashtext(p_from_account_number));

    select a.*, c.*
    into v_from_acc, v_from_customer
    from accounts a
             join customers c on c.customer_id = a.customer_id
    where a.account_number = p_from_account_number
        for update;

    if not found then
        insert into audit_log(actor, operation, details)
        values ('system', 'fund_transfer_failed',
                jsonb_build_object(
                        'reason','from_account_not_found',
                        'from_account', p_from_account_number
                ));
        raise exception 'source account % not found', p_from_account_number;
    end if;

    select a.*, c.*
    into v_to_acc, v_to_customer
    from accounts a
             join customers c on c.customer_id = a.customer_id
    where a.account_number = p_to_account_number
        for update;

    if not found then
        insert into audit_log(actor, operation, details)
        values ('system', 'fund_transfer_failed',
                jsonb_build_object(
                        'reason','to_account_not_found',
                        'to_account', p_to_account_number
                ));
        raise exception 'destination account % not found', p_to_account_number;
    end if;

    if v_from_customer.status <> 'active' or v_from_acc.status <> 'active' then
        insert into audit_log(actor, operation, details)
        values ('system', 'fund_transfer_failed',
                jsonb_build_object(
                        'reason','source_not_active',
                        'customer_status', v_from_customer.status,
                        'account_status',  v_from_acc.status
                ));
        raise exception 'source customer or account not active';
    end if;

    if v_to_customer.status <> 'active' or v_to_acc.status <> 'active' then
        insert into audit_log(actor, operation, details)
        values ('system', 'fund_transfer_failed',
                jsonb_build_object(
                        'reason','destination_not_active',
                        'customer_status', v_to_customer.status,
                        'account_status',  v_to_acc.status
                ));
        raise exception 'destination customer or account not active';
    end if;


    v_amount_from_curr := p_amount;
    if v_from_acc.currency <> p_currency then
        raise exception 'currency of source account (%) differs from transfer currency (%)',
            v_from_acc.currency, p_currency;
    end if;

    v_amount_kzt := fx_convert_to_kzt(v_amount_from_curr, v_from_acc.currency);

    select coalesce(sum(t.amount_kzt), 0)
    into v_today_used_kzt
    from transactions t
    where t.from_account_id = v_from_acc.account_id
      and t.created_at::date = current_date
      and t.status = 'completed';

    v_new_total_kzt := v_today_used_kzt + v_amount_kzt;

    if v_new_total_kzt > v_from_acc.daily_limit_kzt then
        insert into audit_log(actor, operation, details)
        values ('system', 'fund_transfer_failed',
                jsonb_build_object(
                        'reason','daily_limit_exceeded',
                        'today_used_kzt', v_today_used_kzt,
                        'attempt_kzt',    v_amount_kzt,
                        'limit_kzt',      v_from_acc.daily_limit_kzt
                ));
        raise exception 'daily limit exceeded for account %', p_from_account_number;
    end if;

    if v_from_acc.balance < v_amount_from_curr then
        insert into audit_log(actor, operation, details)
        values ('system', 'fund_transfer_failed',
                jsonb_build_object(
                        'reason','insufficient_funds',
                        'balance', v_from_acc.balance,
                        'amount',  v_amount_from_curr
                ));
        raise exception 'insufficient balance on account %', p_from_account_number;
    end if;

    savepoint sp_before_credit;


    update accounts
    set balance = balance - v_amount_from_curr
    where account_id = v_from_acc.account_id;


    if v_to_acc.currency = v_from_acc.currency then
        update accounts
        set balance = balance + v_amount_from_curr
        where account_id = v_to_acc.account_id;
    else
        update accounts
        set balance = balance + (v_amount_from_curr *
                                 (select rate
                                  from exchange_rates
                                  where from_currency = v_from_acc.currency
                                    and to_currency   = v_to_acc.currency
                                  order by valid_from desc limit 1))
        where account_id = v_to_acc.account_id;
    end if;


    insert into transactions(
        from_account_id, to_account_id,
        amount, currency, amount_kzt,
        txn_type, description, status
    )
    values (
               v_from_acc.account_id,
               v_to_acc.account_id,
               v_amount_from_curr,
               v_from_acc.currency,
               v_amount_kzt,
               'transfer',
               p_description,
               'completed'
           )
    returning txn_id into v_txn_id;


    insert into audit_log(actor, operation, details)
    values (
               'system',
               'fund_transfer_success',
               jsonb_build_object(
                       'txn_id', v_txn_id,
                       'from_account', p_from_account_number,
                       'to_account',   p_to_account_number,
                       'amount',       v_amount_from_curr,
                       'currency',     v_from_acc.currency,
                       'amount_kzt',   v_amount_kzt
               )
           );

exception
    when others then
        rollback to sp_before_credit;
        insert into audit_log(actor, operation, details)
        values (
                   'system',
                   'fund_transfer_exception',
                   jsonb_build_object(
                           'from_account', p_from_account_number,
                           'to_account',   p_to_account_number,
                           'amount',       p_amount,
                           'currency',     p_currency,
                           'error_message', sqlerrm
                   )
               );
        raise;
end;
$$;
--task2
create view customer_balance_summary as
    select c.customer_id,c.full_name,c.status,a.account_number,
           a.currency,a.balance,
           fx_convert_to_kzt(a.balance,a.currency) as balance_kzt,
           a.daily_limit_kzt,
           coalesce(daily.used_today_kzt,0) as used_today_kzt,
           round(
           coalesce(daily.used_today_kzt,0)/nullif(a.daily_limit_used_pct,0)*100,2
           ) as daily_limit_used_pct,
        sum(fx_convert_to_kzt(a.balance,a.currency))
            over(partition by c.customer_id) as  total_balance_kzt,
        rank() over(
            order by sum(fx_convert_to_kzt(a.balance,a.currency))
                over(partition by c.customer_id) desc
            ) as wealth_rank
from customers c
left join accounts a on c.customer_id = a.customer_id
left join lateral (
    select sum(t.amount_kzt) as used_today_kzt
    from transactions t
    where t.from_account_id=a.account_id
    and t.created_at::date=current_date
    and t.status='completed'
    ) daily on true;
--view 2
create or replace view daily_transaction_report as
with per_day as (
    select
        date_trunc('day', t.created_at)::date as tx_date,
        t.txn_type,
        sum(t.amount_kzt) as total_kzt,
        count(*)          as txn_count
    from transactions t
    where t.status = 'completed'
    group by date_trunc('day', t.created_at), t.txn_type
)
select
    p.tx_date,
    p.txn_type,
    p.total_kzt,
    p.txn_count,
    round(
            p.total_kzt
                - lag(p.total_kzt) over (partition by p.txn_type order by p.tx_date),
            2
    ) as diff_kzt,
    round(
            (p.total_kzt
                - lag(p.total_kzt) over (partition by p.txn_type order by p.tx_date))
                / nullif(lag(p.total_kzt) over (partition by p.txn_type order by p.tx_date), 0) * 100,
            2
    ) as day_over_day_pct
from per_day p
order by p.tx_date, p.txn_type;
--view 3
create or replace view suspicious_activity_view
            with (security_barrier = true)
as
select
    t.txn_id,
    t.created_at,
    t.from_account_id,
    t.to_account_id,
    t.amount_kzt,
    c.customer_id,
    c.full_name,
    (t.amount_kzt > 5_000_000) as is_large_txn,
    (d.cnt_per_day > 10)       as too_many_per_day,
    exists (
        select 1
        from transactions t2
        where t2.from_account_id = t.from_account_id
          and t2.txn_id <> t.txn_id
          and abs(extract(epoch from (t2.created_at - t.created_at))) < 60
    ) as rapid_sequence
from transactions t
         join accounts a
              on a.account_id = t.from_account_id
         join customers c
              on c.customer_id = a.customer_id
         left join (
    select
        from_account_id,
        created_at::date as tx_date,
        count(*)        as cnt_per_day
    from transactions
    group by from_account_id, created_at::date
) d
                   on d.from_account_id = t.from_account_id
                       and d.tx_date        = t.created_at::date
where t.status   = 'completed'
  and t.txn_type = 'transfer'
  and (
    t.amount_kzt > 5_000_000
        or d.cnt_per_day > 10
        or exists (
        select 1
        from transactions t2
        where t2.from_account_id = t.from_account_id
          and t2.txn_id <> t.txn_id
          and abs(extract(epoch from (t2.created_at - t.created_at))) < 60
    )
    );

--task 3:Performance Optimization with Indexes
create index idx_customers_phone on customers(phone);
create index idx_customers_email on customers(email);
--3.2
create unique index idx_accounts_account_number on accounts(account_number);
--3.3
create index idx_accounts_customer on accounts(customer_id);
--3.4
create index idx_transactions_from_date on transactions(from_account_id,created_at);
--3.5
create index idx_transactions_large_kzt on transactions(amount_kzt)
where amount_kzt>5_000_000;
--3.6
create index idx_transaction_created_at on transactions(created_at);
--3.7
create index idx_exchange_rates_pair_time on exchange_rates(from_currency,to_currency,valid_from desc);
--3.8
create index idx_audit_log_details_gin on audit_log using gin(details);
--task4
--creating table для логов batch_=-выплат
create table salary_batch_log(
    batch_id bigserial primary key ,
    created_at timestamptz not null default now(),
    company_account text not null,
    total_payments int not null,
    success_count int not null,
    failed_count int  not null,
    details jsonb
);


create or replace procedure process_salary_batch(
    p_company_account_number text,
    p_payments               jsonb
)
language plpgsql
as $$
declare
    v_company_acc    accounts%rowtype;
    v_company_kzt    numeric(18,2);
    v_total_needed   numeric(18,2);

    v_elem           jsonb;
    v_emp_acc_num    text;
    v_amount         numeric(18,2);
    v_descr          text;

    v_success_count  int := 0;
    v_failed_count   int := 0;
    v_errors         jsonb := '[]'::jsonb;
begin
    -- 1. block schet companii
    select *
    into v_company_acc
    from accounts a
             join customers c on c.customer_id = a.customer_id
    where a.account_number = p_company_account_number
      and a.status  = 'active'
      and c.status  = 'active'
        for update;

    if not found then
        raise exception 'company account % not found or not active', p_company_account_number;
    end if;

    -- 2. count gen platezh
    v_total_needed := 0;
    for v_elem in
        select * from jsonb_array_elements(p_payments)
        loop
            v_amount := (v_elem->>'amount')::numeric;
            v_total_needed := v_total_needed
                + fx_convert_to_kzt(v_amount, v_company_acc.currency);
        end loop;

    v_company_kzt := fx_convert_to_kzt(v_company_acc.balance, v_company_acc.currency);

    if v_company_kzt < v_total_needed then
        raise exception 'not enough money on company account: have %, need % (kzt)',
            v_company_kzt, v_total_needed;
    end if;

    -- 3. obrabpotka platezh with savepoint
    for v_elem in
        select * from jsonb_array_elements(p_payments)
        loop
            v_emp_acc_num := v_elem->>'employee_account';
            v_amount      := (v_elem->>'amount')::numeric;
            v_descr       := coalesce(v_elem->>'description', 'salary payment');

            savepoint sp_payment;

            begin
                call process_fund_transfer(
                        p_company_account_number,
                        v_emp_acc_num,
                        v_amount,
                        v_company_acc.currency,
                        v_descr || ' (batch)'
                     );

                v_success_count := v_success_count + 1;
            exception
                when others then
                    v_failed_count := v_failed_count + 1;
                    v_errors := v_errors || jsonb_build_object(
                            'employee_account', v_emp_acc_num,
                            'amount',           v_amount,
                            'error',            sqlerrm
                                            );
                    rollback to sp_payment;
            end;
        end loop;

    -- 4.
    insert into salary_batch_log(
        company_account,
        total_payments,
        success_count,
        failed_count,
        details
    )
    values (
               p_company_account_number,
               jsonb_array_length(p_payments),
               v_success_count,
               v_failed_count,
               jsonb_build_object(
                       'errors', v_errors
               )
           );

    insert into audit_log(actor, operation, details)
    values (
               'system',
               'salary_batch_processed',
               jsonb_build_object(
                       'company_account', p_company_account_number,
                       'total',  jsonb_array_length(p_payments),
                       'success', v_success_count,
                       'failed',  v_failed_count
               )
           );
end;
$$;


