-- 3. Practical Tasks
-- 3.1 Setup: Create Test Database
drop table if exists products cascade;
CREATE TABLE accounts (
                          id SERIAL PRIMARY KEY,
                          name VARCHAR(100) NOT NULL,
                          balance DECIMAL(10, 2) DEFAULT 0.00
);
CREATE TABLE products (
                          id SERIAL PRIMARY KEY,
                          shop VARCHAR(100) NOT NULL,
                          product VARCHAR(100) NOT NULL,
                          price DECIMAL(10, 2) NOT NULL
);
insert into accounts(name,balance)
values('Alice',1000.00),
      ('Bob',500.00),
      ('Wally',750.00);
insert into products(shop,product,price)
values('Joe''''s Shop','Coke',2.50),
      ('Joe''''s Shop','Pepsi',3.00);
--3.2 Task 1: Basic Transaction with COMMIT
BEGIN;
UPDATE accounts SET balance = balance - 100.00
WHERE name = 'Alice';
UPDATE accounts SET balance = balance + 100.00
WHERE name = 'Bob';
COMMIT;
--ques
-- a)balance after transaction:
-- alice:900
-- bob:500
-- b)bcs a money transfer is one logical operation,if we do separately -> first will be succeed but the second one will fail
-- c)crash happens before commit, the entire transaction is rolled back , all balances return to their original value
--3.3 Task 2: Using ROLLBACK
BEGIN;
UPDATE accounts SET balance = balance - 500.00
WHERE name = 'Alice';
SELECT * FROM accounts WHERE name = 'Alice';
-- Oops! Wrong amount, let's undo
ROLLBACK;
SELECT * FROM accounts WHERE name = 'Alice';
--ques
-- a) alice update:500.00
-- b) 1000.00
-- c)the user cancel the operation,detect a wrong input
--3.4 Task 3: Working with SAVEPOINTs
BEGIN;
UPDATE accounts SET balance = balance - 100.00
WHERE name = 'Alice';
SAVEPOINT my_savepoint;
UPDATE accounts SET balance = balance + 100.00
WHERE name = 'Bob';
-- Oops, should transfer to Wally instead
ROLLBACK TO my_savepoint;
UPDATE accounts SET balance = balance + 100.00
WHERE name = 'Wally';
--ques
-- a) alice: 900.00; bob:600;wally:850
--c) keep already right values
--B)balance was temporarily updated from 500 to 600 , bob's changes are reverted
--3.5 Task 4: Isolation Level Demonstration
BEGIN TRANSACTION ISOLATION LEVEL READ COMMITTED;
SELECT * FROM products WHERE shop = 'Joe''s Shop';
-- Wait for Terminal 2 to make changes and COMMIT
-- Then re-run:
--Scenario A: READ COMMITTED
SELECT * FROM products WHERE shop = 'Joe''s Shop';
COMMIT;
Terminal 2 (while Terminal 1 is still running):
BEGIN;
DELETE FROM products WHERE shop = 'Joe''s Shop';
INSERT INTO products (shop, product, price)
VALUES ('Joe''s Shop', 'Fanta', 3.50);
COMMIT;
Scenario B: SERIALIZABLE
Repeat the above scenario but use:
BEGIN TRANSACTION ISOLATION LEVEL SERIALIZABLE;
--a) coke pepsi,fanta
--b) terminal 1 does not see terminal 2’s changes during its transaction
--c) read commited: see only commited data,serializable: transactions executed one by one in some order
--3.6 Task 5: Phantom Read Demonstration
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ;
SELECT MAX(price), MIN(price) FROM products
WHERE shop = 'Joe''s Shop';
-- Wait for Terminal 2
SELECT MAX(price), MIN(price) FROM products
WHERE shop = 'Joe''s Shop';
COMMIT;
Terminal 2:
BEGIN;
INSERT INTO products (shop, product, price)
VALUES ('Joe''s Shop', 'Sprite', 4.00);
COMMIT;
--a)Terminal 1 may see updates from Terminal 2, in phantom's read it inserted that match the where condition
--b) number of rows changes because another transaction inserted that match the where condition
--c) serializable
--3.7 Task 6: Dirty Read Demonstration
Terminal 1:
BEGIN TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
SELECT * FROM products WHERE shop = 'Joe''s Shop';
-- Wait for Terminal 2 to UPDATE but NOT commit
SELECT * FROM products WHERE shop = 'Joe''s Shop';
-- Wait for Terminal 2 to ROLLBACK
SELECT * FROM products WHERE shop = 'Joe''s Shop';
COMMIT;
Terminal 2:
BEGIN;
UPDATE products SET price = 99.99
WHERE product = 'Fanta';
-- Wait here (don't commit yet)
-- Then:
ROLLBACK;
--a)second select can show Fanta with price 99.99,problematic bcs reports might be based on invalid values
--b) has not been commited and may be later rolled back
--c)business logic can be based on values that never “existed” officially
--Independent Exercises
--EX1
do $$
    begin
        if(select balance
           from accounts
           where name='Bob') >=200 then
            update accounts
            set balance=balance-200
            where name='Bob';
            update accounts
            set balance=balance+200
            where name='Wally';
        else
            raise exception 'insufficient funds on Bob''s account';
        end if;
    end;
    $$;
--Exercise 2
begin;
insert into products(shop, product, price)
values ('Joe''''s Shop','temp_product',2.50);

savepoint s1;

update products
set price=3.00
where product='temp_product';

savepoint s2;

delete from products
where product='temp_product';

rollback to s1;

commit;
--ex3
insert into accounts (name,balance)
    values ('kbtu',500.00);
begin transaction isolation level read committed;
select balance from accounts
where name='Shared';
--выполнеяем снятие 400
update accounts
set balance=balance-400
where name='Shared';
commit;
--again
update accounts
set balance=balance-400
where name='Shared';
commit;
--100-400=-300 (overspanding)
--demonstrate serializable
update accounts
set balance=balance-400
where name='Shared';
--terminal 1
begin transaction isolation level serializable ;
select balance from accounts where name = 'Shared';
--terminal 2
begin transaction isolation level serializable ;
select balance from accounts where name = 'Shared';
update accounts
set balance=balance-400
where name='Shared';
commit; --so balacne 100 but term1 doesnt know about that
--
update accounts set balance = balance - 400 where name = 'Shared';
commit;
-- will be error smt like serailise access dut ot concurent update, its serialize failure
--Exercise 4
create table sells (
                       shop varchar(100),
                       product varchar(100),
                       price decimal(10,2)
);
insert into sells (shop, product, price) values
                                             ('Joe''s Shop', 'Coke', 2.50),
                                             ('Joe''s Shop', 'Pepsi', 3.00),
                                             ('Joe''s Shop', 'Sprite', 4.00);
--term1
select max(price), min(price)
from sells
where shop = 'Joe''s Shop'; --example: max=4.00 and min=2.50
--term2
update sells
set price = 1.00
where product = 'Sprite';--decrease max
update sells
set price = 10.00
where product = 'Coke';    -- increase min
--coke=10.00
                           --term1
select max(price), min(price)
from sells
where shop = 'Joe''s Shop'; --max=3.00 and min=10.00
--max=3.00
                            --min=10.00
                            тут макс<мин -аномалия
--ternm1
begin transaction isolation level repeatable read;

select max(price), min(price)
from sells
where shop = 'Joe''s Shop';
--term2
update sells set price = 1.00 where product = 'Sprite';
update sells set price = 10.00 where product = 'Coke';
commit; --max=4.00 and min=2.50









