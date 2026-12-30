-- Columnas presentes en el backup de 19/09/2026 y ausentes en la BD actual (29/12/2026).
-- Ejecutar ANTES de un `pg_restore --data-only` del backup 19/09 sobre la BD actual.
-- Son columnas legado: las entidades JPA actuales no las usan, así que no afectan a la app.
-- Ejecutar con: docker exec -i postgres_db psql -U postgres -d athena_db -v ON_ERROR_STOP=1 -f /tmp/align-sept-schema.sql

ALTER TABLE public.producto
    ADD COLUMN IF NOT EXISTS id_area integer,
    ADD COLUMN IF NOT EXISTS bodega integer,
    ADD COLUMN IF NOT EXISTS id_proveedor integer,
    ADD COLUMN IF NOT EXISTS id_ubicacion integer,
    ADD COLUMN IF NOT EXISTS activo character varying(50),
    ADD COLUMN IF NOT EXISTS estado character varying(50),
    ADD COLUMN IF NOT EXISTS tipoproducto character varying(50);

ALTER TABLE public.procedimientos
    ADD COLUMN IF NOT EXISTS oferta character varying(50),
    ADD COLUMN IF NOT EXISTS tipoespecialista integer;

ALTER TABLE public.persona
    ADD COLUMN IF NOT EXISTS id_persona integer;

ALTER TABLE public.citas
    ADD COLUMN IF NOT EXISTS recetario_id integer;

ALTER TABLE public.departamento
    ADD COLUMN IF NOT EXISTS id_pais integer;

ALTER TABLE public.empresa_modulo
    ADD COLUMN IF NOT EXISTS created_at timestamp(6) without time zone;

ALTER TABLE public.tipo_documento
    ADD COLUMN IF NOT EXISTS codigo integer;

ALTER TABLE public.tributos_impuestos
    ADD COLUMN IF NOT EXISTS identificador character varying(255),
    ADD COLUMN IF NOT EXISTS nombre character varying(255);
