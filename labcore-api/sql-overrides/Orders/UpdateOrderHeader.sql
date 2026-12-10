-- CEBAC: igual que la sentencia embebida, sin o_external_id ni o_external_number, que la
-- tabla Ordenes de este Labcore no tiene (ver Orders/InsertOrder.sql de esta carpeta).
-- o_usr_login tiene 20 caracteres y el LIS manda el mail del usuario: se guarda el login de
-- Labcore del usuario que la API encontro (AppUsers) y, si no hay, lo anterior a la arroba
-- recortado a 20. Sin esto, un mail de mas de 20 caracteres corta el alta (error 8152).
-- Parametros: @orderId, @drawnAt, @promisedFor, @centerId, @serviceId, @doctorId,
--             @patientTypeId, @coverageId, @memberNumber, @priorityId, @orderTypeId,
--             @ageInDays, @notes, @diagnosis, @urgent, @createdByUserId, @createdByLogin,
--             @externalId, @externalNumber

UPDATE Ordenes
SET o_fecha_toma      = @drawnAt,
    o_fec_retiro      = COALESCE(@promisedFor, o_fec_retiro),
    o_cen_id          = @centerId,
    o_ser_id          = @serviceId,
    o_med_id          = @doctorId,
    o_tp_id           = @patientTypeId,
    o_cm_id           = @coverageId,
    o_cm_socio        = @memberNumber,
    o_pr_id           = @priorityId,
    o_to_id           = @orderTypeId,
    o_edad            = @ageInDays,
    o_nota            = @notes,
    o_diagnostico     = @diagnosis,
    o_ext_urgente     = @urgent,
    o_usr_id          = COALESCE(@createdByUserId, o_usr_id),
    o_usr_login       = COALESCE(
         (SELECT TOP (1) u.usr_login FROM AppUsers u WHERE u.usr_id = @createdByUserId),
         LEFT(CASE WHEN CHARINDEX('@', @createdByLogin) > 1
                   THEN LEFT(@createdByLogin, CHARINDEX('@', @createdByLogin) - 1)
                   ELSE @createdByLogin END, 20),
         o_usr_login)
WHERE o_id = @orderId;
