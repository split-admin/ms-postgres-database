# Seguridad y acceso a PostgreSQL en edenahealth.ink

La base de datos (`athena_db`, contenedor `postgres_db`, PostgreSQL 17) vive en el
mismo servidor que los backends y el frontend. **No debe exponerse a Internet.**

## 1. Modelo de acceso recomendado

| Quién | Cómo accede | Expuesto a Internet |
|---|---|---|
| 8 microservicios Spring | Red interna Docker `mi_signes_networks` → `postgres_db:5432` | No |
| `postgres-exporter` (Grafana) | Red interna Docker → `postgres_db:5432` | No |
| Administración / DBeaver | Túnel SSH cifrado al servidor → `127.0.0.1:5432` | No (solo SSH 22) |
| Consultas puntuales | `docker exec -it postgres_db psql -U postgres -d athena_db` | No |

En `docker-compose.yml` el puerto está ligado a **loopback**, nunca a `0.0.0.0`:

```yaml
ports:
  - "127.0.0.1:5432:5432"
```

Así `nmap -p 5432 edenahealth.ink` no ve el puerto, y `psql -h edenahealth.ink`
falla, aunque el servidor sea accesible por SSH.

## 2. ¿UFW deshabilita el SSH (puerto 22)?

**No**, si se ejecuta en este orden (el allow va antes del deny y del enable):

```bash
sudo ufw allow OpenSSH          # o: sudo ufw allow 22/tcp
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw status verbose
sudo ufw enable                 # solo DESPUÉS de verificar que 22 está permitido
```

Si tu SSH usa un puerto distinto de 22, añade `sudo ufw allow <puerto>/tcp` antes
de `ufw enable`. En una sesión remota, lo más seguro es no desconectar: abre una
segunda terminal y comprueba `ssh root@edenahealth.ink` antes de cerrar la primera.

Para reforzar SSH: `sudo ufw allow from <TU_IP_PUBLICA> to any port 22 proto tcp`
y desactivar contraseña / usar clave en `/etc/ssh/sshd_config`.

## 3. Conectarse con DBeaver desde Windows

Poder hacer SSH al servidor **no** abre el puerto 5432 en tu PC: si DBeaver apunta
a `localhost:5432`, intenta conectar contra tu propio Windows. Hay que crear el
túnel SSH primero.

### Opción A: túnel con OpenSSH de Windows (recomendado)

```powershell
ssh -N -L 5432:127.0.0.1:5432 root@edenahealth.ink
```

Deja esa terminal abierta y en DBeaver:

- Host: `localhost`
- Port: `5432`
- Database: `athena_db`
- User: `postgres`
- Password: la de `POSTGRES_PASSWORD` en `/opt/edenahealth/ms-postgres-database/docker-compose.yml`
- SSL: `require` o `prefer` (en local dentro del túnel no es obligatorio)

Si ya tienes PostgreSQL local en 5432, usa otro puerto local:
`ssh -N -L 15432:127.0.0.1:5432 root@edenahealth.ink` y pon `15432` en DBeaver.

### Opción B: túnel integrado en DBeaver

En la conexión PostgreSQL → pestaña **SSH**:
- SSH host: `edenahealth.ink`, usuario `root`, autenticación por clave o contraseña.
En la pestaña **Main** (Server):
- Host: `127.0.0.1` (visto desde el servidor, no tu PC)
- Port: `5432`, Database: `athena_db`.

### Opción C: sin abrir ningún puerto ni túnel

```bash
docker exec -it postgres_db psql -U postgres -d athena_db
```

## 4. Endurecimiento adicional

1. **No usar `postgres` (superuser) para las aplicaciones.** Crear un rol con
   permisos solo sobre `athena_db` y actualizar `PGDB_USER` /
   `spring.datasource.username` en los 8 microservicios:
   ```bash
   docker exec -it postgres_db psql -U postgres -d athena_db \
     -c "CREATE ROLE edena_app LOGIN PASSWORD '<password-largo-aleatorio>';" \
     -c "GRANT CONNECT ON DATABASE athena_db TO edena_app;" \
     -c "GRANT USAGE, CREATE ON SCHEMA public TO edena_app;" \
     -c "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO edena_app;" \
     -c "GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO edena_app;" \
     -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO edena_app;" \
     -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO edena_app;"
   ```
2. **Exporter de solo lectura**: crear un rol `pg_exporter` con `pg_monitor` y
   `CONNECT` sobre `athena_db`, y usarlo en `DATA_SOURCE_NAME` de
   `nginx-stack/docker-compose-prod.yml` en lugar de `postgres`.
3. **Grafana → PostgreSQL**: si añadiste el datasource `grafana-postgresql-datasource`,
   su URL debe ser `postgres_db:5432` (red Docker), **no** `edenahealth.ink:5432`
   (5432 no es público). Mejor aún, usar el rol de solo lectura del punto 2.
4. **Backups automáticos** (dentro del servidor, cifrados y fuera del volumen):
   ```bash
   mkdir -p /opt/edenahealth/backups
   docker exec postgres_db pg_dump -U postgres -Fc -d athena_db \
     > /opt/edenahealth/backups/athena_db-$(date +%F).dump
   ```
5. **Contraseña fuerte** y rotación de la de `postgres`; `pg_hba.conf` de la
   imagen oficial ya usa `scram-sha-256` para conexiones TCP.
6. Tras cambiar `docker-compose.yml`, aplicar con:
   ```bash
   cd /opt/edenahealth/ms-postgres-database
   sudo docker compose -f docker-compose.yml up -d --force-recreate
   ```
   El volumen `postgres_data` se conserva; solo hay unos segundos de corte.

## 5. Restauración: por qué faltan tablas o columnas

`pg_restore` **no altera tablas que ya existen**. Si `athena_db` no estaba vacía,
cada `CREATE TABLE` produce `relation "..." already exists` y se omite; las
columnas nuevas de esa tabla nunca se añaden (el dump no trae `ALTER TABLE ADD
COLUMN`). De ahí los `1702 errors ignored on restore: 1702` y las columnas
faltantes.

Solución: restaurar **siempre sobre una base vacía** con el cliente `pg_restore`
de la misma versión del servidor (PG17, dentro del contenedor), y sin ignorar
errores:

```bash
cd /opt/edenahealth/ms-postgres-database
# Primero en BD de prueba, sin tocar producción:
sudo ./restore-athena.sh /ruta/al/dump-athena_db-202609191209
# Tras verificar el número de tablas (267 en ese dump):
sudo ./restore-athena.sh /ruta/al/dump-athena_db-202609191209 --replace
```

El script hace backup previo de `athena_db`, la recrea vacía, restaura con
`--exit-on-error` y comprueba que el número de tablas coincida con el dump.
