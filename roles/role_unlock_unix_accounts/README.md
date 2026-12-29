# **README**

## **Desbloqueo y Retiro de Expiración de Cuentas LINUX/LINUX/UNIX**

## **Introducción**

El proyecto **Unlocking LINUX/LINUX/UNIX Accounts** automatiza en **AWX / Red Hat Ansible Automation Platform (AAP)** la ejecución controlada del script validado del cliente (`Desbloqueo_Cuentas.sh`, conservado **100% intacto byte a byte** en `roles/role_unlock_LINUX/UNIX_accounts/files/Desbloqueo_Cuentas.sh`) para:

| Fase | Descripción |
| :--- | :--- |
| **1. Validación** | Valida formato de folio Helix (`CRQ`/`INC`/`REQ` + 12 dígitos), parámetros de encuesta, sanitización de usuarios (prevención de inyección) y correos destinatarios. |
| **2. Ejecución remota** | Copia y ejecuta `Desbloqueo_Cuentas.sh` localmente en cada servidor LINUX/UNIX objetivo, recolecta logs temporales y los elimina de `/tmp` dejando únicamente `/var/log/unlock_accounts.log`. |
| **3. Reporte consolidado** | Genera un único reporte consolidado (cuerpo **HTML** + adjunto **CSV** + adjunto opcional **ZIP** con logs crudos) y lo envía por correo mediante relay SMTP puerto `25` sin autenticación. |

## **Sistemas operativos soportados**

- **Linux** (RHEL, SUSE, etc.) — cobertura principal
- **Solaris** (`SunOS`)
- **AIX**

> **Nota para Solaris / AIX:** Consultar los ejemplos en `inventories/example/group_vars/solaris.yml` y `inventories/example/group_vars/aix.yml` para configurar `ansible_python_interpreter`, `shell_remoto` (p. ej. `/usr/xpg4/bin/sh` en Solaris 10 si `/bin/sh` no soporta POSIX moderno) o `dir_temporal_remoto` si `/tmp` está montado con `noexec`.

## **Configuración en AWX / AAP**

1. **Project**: Apuntar al repositorio Git. Al sincronizar, AWX/AAP leerá `collections/requirements.yml` para asegurar `community.general`.
2. **Inventory / Extra Vars**: Configurar las variables de SMTP en el inventario (o variables de grupo):
   ```yaml
   smtp_host: "IP_O_FQDN_DEL_RELAY_SMTP"
   smtp_port: 25
   smtp_secure: "never"
   smtp_from: "ansible-LINUX/UNIX-unlock@company-x.local"
   ```
3. **Job Template**:
   - **Playbook**: `main_unlock_LINUX/UNIX_accounts.yml`
   - **Credentials**: Credencial SSH/Machine con privilegios `sudo` (o `su` según SO).
   - **Limit**: Habilitar *Prompt on launch* para seleccionar los servidores a intervenir.
   - **Survey**: Cargar los campos definidos en `awx/survey_spec.json`.

## **Instrucciones de uso (Encuesta AWX / AAP)**

1. Hacer clic en **Launch** sobre la plantilla del Job Template.
2. En **Limit**, indicar los equipos objetivo (ej. `srv-lin-01.* srv-lin-02.*`).
3. Completar la encuesta:
   - **Ingrese Folio Helix**: `CRQ`, `INC` o `REQ` + 12 dígitos (ej. `CRQ000000012345`).
   - **Modo de ejecución**:
     - `dry_run` *(recomendado como primer paso)*: solo audita cuentas bloqueadas/expiradas sin modificar nada (`--dry-run`).
     - `ejecutar`: aplica desbloqueo y/o retiro de expiración (`--yes`).
   - **Alcance de la tarea**:
     - `ambos`: desbloqueo y retiro de expiración.
     - `solo_desbloqueo`: pasa `--skip-unexpire`.
     - `solo_expiracion`: pasa `--skip-unlock`.
   - **Umbral de días de expiración**: entero >= 0 (por defecto `8`, pasa `--days 8`).
   - **Usuarios específicos (Opcional)**: vacío para todas las cuentas no-sistema; o lista separada por espacios, comas o saltos de línea.
   - **Destinatarios del reporte por correo**: direcciones separadas por coma.
   - **Adjuntar archivo ZIP con logs crudos originales**: `si` o `no`.
4. Revisar vista previa y ejecutar (**Launch**).

## **Resultados y evidencias**

- **Salida del Job en AWX/AAP**: Muestra el resumen consolidado de hosts OK, con error, inaccesibles y conteo total de cuentas.
- **Correo electrónico consolidado**:
  - Cuerpo **HTML** con tarjetas ejecutivas, tabla por servidor y tabla detallada por cuenta.
  - Adjunto **CSV** (`reporte_consolidado_<ejecucion_id>.csv`) listo para Excel/auditoría.
  - Adjunto **ZIP** opcional (`evidencias_logs_<ejecucion_id>.zip`) con los logs crudos originales por servidor (`stdout.log`, `cuentas_desbloqueadas.log`, `cuentas_sin_expiracion.log`, `stderr.log`, `resumen_host.txt`).
- **Bitácora local en cada servidor**: Los logs temporales en `/tmp` y el script temporal se eliminan automáticamente al finalizar; se conserva únicamente `/var/log/unlock_accounts.log`.
- **Manejo de incidencias**: Incluso si uno o varios hosts son inaccesibles (`UNREACHABLE`) o arrojan error, el correo consolidado **siempre se envía** reportando la falla, y al final el Job finaliza en estado fallido para visibilidad operativa.
