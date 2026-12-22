BEGIN;
CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE SCHEMA clinic;
SET search_path = clinic, public;
SET TIME ZONE 'Europe/Moscow';

CREATE TABLE specialization (
 id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 название varchar(100) NOT NULL UNIQUE,
 длительность_мин smallint NOT NULL CHECK (длительность_мин > 0)
);
CREATE TABLE doctor (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 фио varchar(150) NOT NULL, кабинет varchar(10) NOT NULL,
 телефон varchar(20) NOT NULL,
 специализация integer NOT NULL REFERENCES specialization
   ON UPDATE CASCADE ON DELETE RESTRICT
);
CREATE TABLE doctor_schedule (
 id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 врач uuid NOT NULL REFERENCES doctor ON UPDATE CASCADE ON DELETE CASCADE,
 день_недели smallint NOT NULL CHECK (день_недели BETWEEN 1 AND 7),
 время_начала time NOT NULL, время_окончания time NOT NULL,
 дата_начала_действия date NOT NULL, дата_окончания_действия date,
 CONSTRAINT shift_time CHECK (время_окончания > время_начала),
 CONSTRAINT shift_dates CHECK (дата_окончания_действия IS NULL OR
   дата_окончания_действия >= дата_начала_действия)
);
CREATE INDEX idx_schedule ON doctor_schedule (врач, день_недели);

CREATE TABLE patient (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 фио varchar(150) NOT NULL, телефон varchar(20) NOT NULL UNIQUE,
 email varchar(254), дата_рождения date NOT NULL
   CHECK (дата_рождения >= DATE '1900-01-01'), полис_дмс varchar(30)
);
CREATE TABLE appointment (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 пациент uuid NOT NULL REFERENCES patient ON UPDATE CASCADE ON DELETE RESTRICT,
 врач uuid NOT NULL REFERENCES doctor ON UPDATE CASCADE ON DELETE RESTRICT,
 начало_слота timestamptz NOT NULL, конец_слота timestamptz NOT NULL,
 статус varchar(20) NOT NULL CHECK (статус IN
   ('запланирована','подтверждена','завершена','отменена')),
 тип_оплаты varchar(20) NOT NULL CHECK (тип_оплаты IN ('ДМС','платно')),
 полис varchar(30), создано timestamptz NOT NULL DEFAULT now(),
 CONSTRAINT slot_time CHECK (конец_слота > начало_слота),
 CONSTRAINT policy_required CHECK (тип_оплаты <> 'ДМС' OR
   NULLIF(trim(полис),'') IS NOT NULL),
 CONSTRAINT no_patient_overlap EXCLUDE USING gist
   (пациент WITH =, tstzrange(начало_слота,конец_слота,'[)') WITH &&)
   WHERE (статус <> 'отменена')
);
CREATE UNIQUE INDEX uniq_active_slot ON appointment (врач,начало_слота)
 WHERE статус <> 'отменена';
CREATE INDEX idx_appointment_patient ON appointment
 (пациент,начало_слота DESC) INCLUDE (врач,статус);

CREATE TABLE medical_record (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 запись uuid NOT NULL UNIQUE REFERENCES appointment
   ON UPDATE CASCADE ON DELETE RESTRICT,
 диагноз text NOT NULL, рекомендации text,
 дата_внесения date NOT NULL DEFAULT current_date
);

CREATE FUNCTION can_cancel(t timestamptz, moment timestamptz)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
 SELECT t >= moment + interval '2 hours'
$$;

-- Снимок допустимых интервалов для заданной даты
CREATE FUNCTION slots(day0 date)
RETURNS TABLE (doc uuid, t1 timestamptz, t2 timestamptz)
LANGUAGE sql STABLE SET timezone = 'Europe/Moscow'
SET search_path = clinic, public AS $$
 SELECT DISTINCT d.id, x, x + step
 FROM doctor_schedule r JOIN doctor d ON d.id=r.врач
 JOIN specialization s ON s.id=d.специализация
 CROSS JOIN LATERAL make_interval(mins=>s.длительность_мин) step
 CROSS JOIN LATERAL generate_series(day0+r.время_начала,
   day0+r.время_окончания-step,step) x
 WHERE r.день_недели=extract(isodow FROM day0)
 AND day0 >= r.дата_начала_действия
 AND (r.дата_окончания_действия IS NULL OR day0<=r.дата_окончания_действия)
$$;

CREATE FUNCTION validate_visit() RETURNS trigger LANGUAGE plpgsql
SET search_path = clinic, public SET timezone = 'Europe/Moscow' AS $$
BEGIN
 IF TG_OP='UPDATE' AND NEW.статус<>OLD.статус
   AND NEW.статус IN ('запланирована','подтверждена','завершена','отменена') THEN
   IF NOT ((OLD.статус='запланирована' AND NEW.статус='подтверждена')
     OR (OLD.статус='подтверждена' AND NEW.статус IN ('завершена','отменена'))) THEN
     RAISE EXCEPTION 'Б11. Недопустимый переход статуса';
   END IF;
   IF NEW.статус='отменена' AND NOT can_cancel(OLD.начало_слота,statement_timestamp())
     AND NOT pg_has_role(current_user,
       (SELECT nspowner FROM pg_namespace WHERE nspname='clinic'),'USAGE') THEN
     RAISE EXCEPTION 'Б4. До приёма меньше двух часов';
   END IF;
 END IF;
 IF TG_OP='INSERT' OR (NEW.врач,NEW.начало_слота,NEW.конец_слота)
   IS DISTINCT FROM (OLD.врач,OLD.начало_слота,OLD.конец_слота) THEN
   IF NEW.конец_слота>NEW.начало_слота AND NOT EXISTS
    (SELECT FROM slots(NEW.начало_слота::date)
     WHERE doc=NEW.врач AND t1=NEW.начало_слота AND t2=NEW.конец_слота)
   THEN RAISE EXCEPTION 'Б2/Б3. Интервал не соответствует расписанию';
   END IF;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER visit_check BEFORE INSERT OR UPDATE ON appointment
 FOR EACH ROW EXECUTE FUNCTION validate_visit();

CREATE FUNCTION validate_card() RETURNS trigger LANGUAGE plpgsql
SET search_path = clinic, public AS $$
BEGIN
 IF NOT EXISTS (SELECT FROM appointment WHERE id=NEW.запись
   AND статус='завершена' FOR UPDATE) THEN
   RAISE EXCEPTION 'Б7. Приём не завершён';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER card_check BEFORE INSERT OR UPDATE ON medical_record
 FOR EACH ROW EXECUTE FUNCTION validate_card();

CREATE VIEW visits AS
 SELECT a.id, a.начало_слота AS время, d.фио AS врач, d.кабинет,
   p.фио AS пациент, p.телефон, s.название, a.статус, a.тип_оплаты,
   extract(epoch FROM a.конец_слота-a.начало_слота)/60 AS минут
 FROM appointment a JOIN doctor d ON d.id=a.врач
 JOIN patient p ON p.id=a.пациент JOIN specialization s ON s.id=d.специализация;

CREATE VIEW workload AS
 SELECT (время AT TIME ZONE 'Europe/Moscow')::date AS день, врач, кабинет,
   count(*) FILTER (WHERE статус<>'отменена') AS принято_заявок,
   count(*) FILTER (WHERE статус='завершена') AS завершено,
   count(*) FILTER (WHERE статус='отменена') AS отменено
 FROM visits GROUP BY 1,2,3;

INSERT INTO specialization (название,длительность_мин) VALUES
 ('Терапия',30),('Хирургия',60),('Неврология',40),
 ('Кардиология',30),('Офтальмология',20);

INSERT INTO doctor (фио,кабинет,телефон,специализация)
 SELECT n, 100+i, '+700000001'||lpad(i::text,2,'0'), 1+(i-1)%5
 FROM unnest(ARRAY['Орлова А.В.','Соколов И.М.','Ким Д.О.','Левин С.А.',
 'Волкова М.Д.','Петров А.Е.','Котов Р.С.','Зорина И.Л.','Ли Я.К.',
 'Смирнова В.Н.']) WITH ORDINALITY AS t(n,i);

INSERT INTO doctor_schedule (врач,день_недели,время_начала,время_окончания,
 дата_начала_действия,дата_окончания_действия)
 SELECT id, k, '09:00','12:00','2026-01-01',
   CASE WHEN k=5 THEN DATE '2026-12-31' END
 FROM doctor CROSS JOIN generate_series(1,5) k;

INSERT INTO patient (фио,телефон,email,дата_рождения,полис_дмс)
 SELECT n, '+700000002'||lpad(i::text,2,'0'),
   CASE WHEN i%3<>0 THEN 'p'||i||'@example.org' END,
   DATE '1980-03-01'+(i*365)::int,
   CASE WHEN i%2=1 THEN 'DMS-'||i END
 FROM unnest(ARRAY['Мирова Е.И.','Громов В.О.','Белова Ю.П.','Фомин П.И.',
 'Носов Л.Д.','Усова Я.С.','Рыбак О.В.','Серов М.А.','Егорова Т.Р.',
 'Лапин К.Е.']) WITH ORDINALITY AS t(n,i);

-- Десять завершённых визитов и десять заявок на следующую неделю
INSERT INTO appointment (пациент,врач,начало_слота,конец_слота,
 статус,тип_оплаты,полис,создано)
 SELECT p.id,d.id,t1,t2,
   CASE WHEN k=0 THEN 'завершена' WHEN кабинет IN ('103','105') THEN 'отменена'
        WHEN кабинет::int%2=0 THEN 'запланирована' ELSE 'подтверждена' END,
   CASE WHEN полис_дмс IS NULL THEN 'платно' ELSE 'ДМС' END,
   полис_дмс,t1-interval '10 days'
 FROM (VALUES (0),(7)) v(k)
 CROSS JOIN LATERAL slots(DATE '2026-10-12'+k)
 JOIN doctor d ON d.id=doc
 JOIN patient p ON right(p.телефон,2)=right(d.кабинет,2)
 WHERE t1::time='09:00';

INSERT INTO medical_record (запись,диагноз,рекомендации,дата_внесения)
 SELECT id,'Профилактический осмотр',
   CASE WHEN тип_оплаты='ДМС' THEN 'Плановый контроль' END,начало_слота::date
 FROM appointment WHERE статус='завершена';

-- После импорта истории новые записи начинаются с первого статуса.
CREATE FUNCTION check_initial() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 IF NEW.статус IN ('подтверждена','завершена','отменена') THEN
   RAISE EXCEPTION 'Б11. Начальный статус — запланирована';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER initial_status BEFORE INSERT ON appointment
 FOR EACH ROW EXECUTE FUNCTION check_initial();

CREATE FUNCTION weekend_check() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 IF NEW.день_недели IN (6,7) AND
   current_setting('clinic.allow_weekend',true) IS DISTINCT FROM 'on' THEN
   RAISE EXCEPTION 'Б10. Выходной не согласован';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER weekend BEFORE INSERT OR UPDATE ON doctor_schedule
 FOR EACH ROW EXECUTE FUNCTION weekend_check();
COMMIT;

-- 1. Свободные слоты терапевта в кабинете 101 на 19 октября
SELECT d.фио, t1::time AS начало, t2::time AS конец
FROM slots('2026-10-19') JOIN doctor d ON doc=d.id
WHERE кабинет='101' AND NOT EXISTS (
 SELECT FROM appointment WHERE врач=doc AND статус<>'отменена'
 AND начало_слота=t1)
ORDER BY t1;
-- 2. Личный кабинет пациента
SELECT время::date AS дата, время::time AS начало, врач, статус, тип_оплаты
FROM visits WHERE телефон='+70000000201' ORDER BY время DESC;
-- 3. Список пациентов врача на день
SELECT время::time AS начало, пациент, статус, кабинет FROM visits
WHERE кабинет='102' AND время::date='2026-10-19' AND статус<>'отменена'
ORDER BY время;
-- 4. История заключений пациента
SELECT дата_внесения, врач, диагноз, рекомендации
FROM visits v JOIN medical_record m ON m.запись=v.id
WHERE телефон='+70000000201' ORDER BY дата_внесения DESC;
-- 5. Загрузка врачей за октябрь по числу записей без отмен
SELECT врач, sum(принято_заявок) AS записей, sum(завершено) AS визитов,
 sum(отменено) AS отмен FROM workload
WHERE день BETWEEN '2026-10-01' AND '2026-10-31'
GROUP BY врач,кабинет ORDER BY записей DESC,кабинет;
-- 6. Три специальности с наибольшей суммой минут завершённых приёмов
SELECT название, count(*) AS визитов, sum(минут)::int AS всего_мин,
 round(avg(минут),1) AS среднее_мин FROM visits
WHERE статус='завершена' GROUP BY название
ORDER BY всего_мин DESC,название COLLATE "C" LIMIT 3;
-- 7. Повторный поиск после отмены в кабинете 103
SELECT d.кабинет,t1::time AS свободно FROM slots('2026-10-19')
JOIN doctor d ON d.id=doc WHERE кабинет='103' AND t1::time='09:00'
AND NOT EXISTS (SELECT FROM appointment WHERE врач=doc
 AND начало_слота=t1 AND статус<>'отменена');
-- 8. Граница отмены пациентом для приёма в 12 часов
SELECT can_cancel('2026-10-19 12:00','2026-10-19 10:00') AS ровно_2ч,
 can_cancel('2026-10-19 12:00','2026-10-19 10:01') AS осталось_119_мин;

-- 1. Б8. Повтор ID
DO $test$
BEGIN
 INSERT INTO patient(id,фио,телефон,дата_рождения) SELECT id,фио,'000',дата_рождения FROM patient LIMIT 1;
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 1 не прошёл';
EXCEPTION WHEN SQLSTATE '23505' THEN
 RAISE NOTICE 'OK 1 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 2. Несуществующая специальность
DO $test$
BEGIN
 UPDATE doctor SET специализация=-1;
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 2 не прошёл';
EXCEPTION WHEN SQLSTATE '23503' THEN
 RAISE NOTICE 'OK 2 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 3. Б9. Повтор телефона
DO $test$
BEGIN
 UPDATE patient SET телефон='+70000000201' WHERE телефон='+70000000202';
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 3 не прошёл';
EXCEPTION WHEN SQLSTATE '23505' THEN
 RAISE NOTICE 'OK 3 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 4. Повтор названия
DO $test$
BEGIN
 INSERT INTO specialization(название,длительность_мин) VALUES ('Терапия',30);
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 4 не прошёл';
EXCEPTION WHEN SQLSTATE '23505' THEN
 RAISE NOTICE 'OK 4 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 5. CHECK · specialization
DO $test$
BEGIN
 UPDATE specialization SET длительность_мин=0;
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 5 не прошёл';
EXCEPTION WHEN SQLSTATE '23514' THEN
 RAISE NOTICE 'OK 5 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 6. CHECK · doctor_schedule
DO $test$
BEGIN
 UPDATE doctor_schedule SET день_недели=8;
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 6 не прошёл';
EXCEPTION WHEN SQLSTATE '23514' THEN
 RAISE NOTICE 'OK 6 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 7. CHECK · doctor_schedule
DO $test$
BEGIN
 UPDATE doctor_schedule SET время_окончания=время_начала;
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 7 не прошёл';
EXCEPTION WHEN SQLSTATE '23514' THEN
 RAISE NOTICE 'OK 7 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 8. CHECK · doctor_schedule
DO $test$
BEGIN
 UPDATE doctor_schedule SET дата_окончания_действия='2025-01-01';
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 8 не прошёл';
EXCEPTION WHEN SQLSTATE '23514' THEN
 RAISE NOTICE 'OK 8 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 9. CHECK · patient
DO $test$
BEGIN
 UPDATE patient SET дата_рождения='1899-12-31';
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 9 не прошёл';
EXCEPTION WHEN SQLSTATE '23514' THEN
 RAISE NOTICE 'OK 9 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 10. CHECK · appointment
DO $test$
BEGIN
 UPDATE appointment SET конец_слота=начало_слота;
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 10 не прошёл';
EXCEPTION WHEN SQLSTATE '23514' THEN
 RAISE NOTICE 'OK 10 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 11. CHECK · appointment
DO $test$
BEGIN
 UPDATE appointment SET статус='ошибка';
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 11 не прошёл';
EXCEPTION WHEN SQLSTATE '23514' THEN
 RAISE NOTICE 'OK 11 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 12. CHECK · appointment
DO $test$
BEGIN
 UPDATE appointment SET тип_оплаты='иная';
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 12 не прошёл';
EXCEPTION WHEN SQLSTATE '23514' THEN
 RAISE NOTICE 'OK 12 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 13. CHECK · appointment
DO $test$
BEGIN
 UPDATE appointment SET полис=NULL WHERE тип_оплаты='ДМС';
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 13 не прошёл';
EXCEPTION WHEN SQLSTATE '23514' THEN
 RAISE NOTICE 'OK 13 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 14. Б1. Занятый слот
DO $test$
BEGIN
 INSERT INTO appointment(пациент,врач,начало_слота,конец_слота,статус,тип_оплаты)
 SELECT p.id,d.id,t1,t2,'запланирована','платно'
 FROM slots('2026-10-19') JOIN doctor d ON d.id=doc CROSS JOIN patient p
 WHERE кабинет='101' AND t1::time='09:00' AND p.телефон='+70000000203';
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 14 не прошёл';
EXCEPTION WHEN SQLSTATE '23505' THEN
 RAISE NOTICE 'OK 14 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 15. Б5. Два врача в одно время
DO $test$
BEGIN
 UPDATE appointment SET пациент=(SELECT id FROM patient WHERE телефон='+70000000201')
 WHERE врач=(SELECT id FROM doctor WHERE кабинет='102') AND статус='запланирована';
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 15 не прошёл';
EXCEPTION WHEN SQLSTATE '23P01' THEN
 RAISE NOTICE 'OK 15 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 16. Б2. Нерабочее время
DO $test$
BEGIN
 UPDATE appointment SET начало_слота=начало_слота+interval '8 h', конец_слота=конец_слота+interval '8 h' WHERE статус='запланирована';
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 16 не прошёл';
EXCEPTION WHEN SQLSTATE 'P0001' THEN
 RAISE NOTICE 'OK 16 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 17. Б3. Неверная длительность
DO $test$
BEGIN
 UPDATE appointment SET конец_слота=конец_слота+interval '1 min' WHERE статус='запланирована';
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 17 не прошёл';
EXCEPTION WHEN SQLSTATE 'P0001' THEN
 RAISE NOTICE 'OK 17 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 18. Б11. Пропуск подтверждения
DO $test$
BEGIN
 UPDATE appointment SET статус='завершена' WHERE статус='запланирована';
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 18 не прошёл';
EXCEPTION WHEN SQLSTATE 'P0001' THEN
 RAISE NOTICE 'OK 18 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 19. Б7. Приём ещё впереди
DO $test$
BEGIN
 INSERT INTO medical_record(запись,диагноз) SELECT id,'Тест' FROM appointment WHERE статус='запланирована' LIMIT 1;
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 19 не прошёл';
EXCEPTION WHEN SQLSTATE 'P0001' THEN
 RAISE NOTICE 'OK 19 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 20. Б7. Вторая карта
DO $test$
BEGIN
 INSERT INTO medical_record(запись,диагноз) SELECT запись,'Тест' FROM medical_record LIMIT 1;
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 20 не прошёл';
EXCEPTION WHEN SQLSTATE '23505' THEN
 RAISE NOTICE 'OK 20 [%] %', SQLSTATE, SQLERRM;
END $test$;

-- 21. Б10. Работа в субботу
DO $test$
BEGIN
 UPDATE doctor_schedule SET день_недели=6;
 RAISE EXCEPTION USING ERRCODE='Z9999', MESSAGE='Тест 21 не прошёл';
EXCEPTION WHEN SQLSTATE 'P0001' THEN
 RAISE NOTICE 'OK 21 [%] %', SQLSTATE, SQLERRM;
END $test$;
