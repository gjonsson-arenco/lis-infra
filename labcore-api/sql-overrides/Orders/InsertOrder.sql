-- CEBAC: la tabla Ordenes de este Labcore no tiene o_external_id ni o_external_number
-- (el id y el numero de la orden en el sistema de origen). Es la sentencia embebida sin
-- esas dos columnas; los parametros @externalId y @externalNumber llegan y no se usan.
-- El numero del LIS ya viaja como o_numero, asi que la orden se sigue reconociendo.
-- Si alguna vez se agregan las columnas en Labcore, borrar este archivo.
-- Parametros: @number, @drawnAt, @promisedFor, @patientId, @centerId, @serviceId, @doctorId,
--             @patientTypeId, @coverageId, @memberNumber, @priorityId, @orderTypeId,
--             @ageInDays, @notes, @diagnosis, @urgent, @createdByUserId, @createdByLogin,
--             @externalId, @externalNumber

INSERT INTO Ordenes
    (o_numero, o_fecha_toma, o_fec_retiro, o_his_id, o_cen_id, o_ser_id, o_med_id, o_tp_id,
     o_cm_id, o_cm_socio, o_pr_id, o_to_id, o_edad, o_nota, o_diagnostico,
     o_ext_urgente, o_usr_id, o_usr_login)
VALUES
    (@number, @drawnAt, @promisedFor, @patientId, @centerId, @serviceId, @doctorId, @patientTypeId,
     @coverageId, @memberNumber, @priorityId, @orderTypeId, @ageInDays, @notes, @diagnosis,
     @urgent, @createdByUserId, @createdByLogin);

SELECT CAST(SCOPE_IDENTITY() AS INT);
