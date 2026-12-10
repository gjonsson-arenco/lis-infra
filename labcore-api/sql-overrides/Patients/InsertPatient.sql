-- CEBAC: la tabla Historias de este Labcore no tiene h_external_id (el id del paciente en el
-- sistema de origen). Es la sentencia embebida sin esa columna; el parametro @externalId
-- llega y no se usa. El enlace entre el paciente del LIS y su Historia lo guarda el LIS:
-- aprende el h_id del patientId que devuelve el alta y lo manda en las ordenes siguientes.
-- Si alguna vez se agrega la columna en Labcore, borrar este archivo.
-- SCOPE_IDENTITY en vez de @@IDENTITY: si la tabla tiene triggers, @@IDENTITY devuelve el
-- id insertado por el trigger en otra tabla.
-- El tipo de documento va en h_tipo_identificacion (el ti_id como texto), que es la
-- columna que la aplicacion Labcore lee; h_ti_id se completa igual por consistencia.
-- Parametros: @documentNumber, @documentTypeId, @firstName, @lastName, @birthDate,
--             @sex, @email, @phone, @mobilePhone, @coverageId, @memberNumber, @externalId

INSERT INTO Historias
    (h_numero, h_ti_id, h_tipo_identificacion, h_nombres, h_apellido1, h_fecha_nacimiento,
     h_sexo, h_mail, h_telefono, h_telefono_cel, h_cm_id, h_cm_socio, h_fecha)
VALUES
    (@documentNumber, @documentTypeId, ISNULL(CAST(@documentTypeId AS VARCHAR(10)), ''),
     @firstName, @lastName, @birthDate,
     @sex, @email, @phone, @mobilePhone, @coverageId, @memberNumber, SYSDATETIME());

SELECT CAST(SCOPE_IDENTITY() AS INT);
