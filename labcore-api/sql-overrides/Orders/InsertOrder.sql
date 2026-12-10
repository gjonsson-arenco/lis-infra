-- CEBAC: la tabla Ordenes de este Labcore no tiene o_external_id ni o_external_number
-- (el id y el numero de la orden en el sistema de origen). Es la sentencia embebida sin
-- esas dos columnas; los parametros @externalId y @externalNumber llegan y no se usan.
-- El numero del LIS ya viaja como o_numero, asi que la orden se sigue reconociendo.
-- Si alguna vez se agregan las columnas en Labcore, borrar este archivo.
-- o_usr_login tiene 20 caracteres y el LIS manda el mail del usuario: se guarda el login de
-- Labcore del usuario que la API encontro (AppUsers) y, si no hay, lo anterior a la arroba
-- recortado a 20. Sin esto, un mail de mas de 20 caracteres corta el alta (error 8152).
-- Parametros: @number, @drawnAt, @promisedFor, @patientId, @centerId, @serviceId, @doctorId,
--             @patientTypeId, @coverageId, @memberNumber, @priorityId, @orderTypeId,
--             @ageInDays, @notes, @diagnosis, @urgent, @createdByUserId, @createdByLogin,
--             @externalId, @externalNumber

INSERT INTO Ordenes
    (o_numero, o_fecha_toma, o_fec_retiro, o_his_id, o_cen_id, o_ser_id, o_med_id, o_tp_id,
     o_cm_id, o_cm_socio, o_pr_id, o_to_id, o_edad, o_nota, o_diagnostico,
     o_ext_urgente, o_usr_id, o_usr_login)
SELECT
     @number, @drawnAt, @promisedFor, @patientId, @centerId, @serviceId, @doctorId, @patientTypeId,
     @coverageId, @memberNumber, @priorityId, @orderTypeId, @ageInDays, @notes, @diagnosis,
     @urgent, @createdByUserId,
     COALESCE(
         (SELECT TOP (1) u.usr_login FROM AppUsers u WHERE u.usr_id = @createdByUserId),
         LEFT(CASE WHEN CHARINDEX('@', @createdByLogin) > 1
                   THEN LEFT(@createdByLogin, CHARINDEX('@', @createdByLogin) - 1)
                   ELSE @createdByLogin END, 20));

SELECT CAST(SCOPE_IDENTITY() AS INT);
