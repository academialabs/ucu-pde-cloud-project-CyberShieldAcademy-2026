# CyberShield Academy — Demo de recuperación ante desastres

Guía reproducible · 30 de noviembre de 2026 · Región A: us-east-1 · Región B: us-east-2

## 1. Orden y condiciones de la demostración

Secuencia: Deploy (solo si hace falta) → datos y backup en A → detener A → Failover → verificar B → Failback → backup final → Destroy de A.

Esta guía simula la caída del servidor de A, no una interrupción real de toda una región de AWS. Se usan solamente datos de prueba. No reiniciar A mientras B sea el escritor activo.

El operador ejecuta las acciones que modifican AWS únicamente después de acordarlas con su compañero y revisar los planes. Esta guía no ejecuta ninguna acción por sí misma.

Costos: mientras B está activo se suman EC2, EBS, IPv4 pública y observabilidad. No dejar ambos servidores activos después de la prueba. S3, logs y alarmas conservados pueden seguir generando cargos. AWS Budgets avisa, pero no detiene recursos.

Antes de grabar:

- Los cambios necesarios deben estar publicados en main. No cambiar código durante la prueba.
- A debe responder correctamente y B debe tener su bucket, sin compute activo.
- El backend de B debe estar en us-east-2 y los workflows deben poder autenticarse mediante OIDC.
- Los cuatro environments de GitHub deben tener sus roles y regiones correctos; los de despliegue necesitan aprobación y restricción a main.
- Configurar ALLOWED_HTTP_CIDRS como lista JSON con las IP públicas reales de quienes verán la aplicación. No usar una cadena vacía.
- Configurar AWS_WORKLOAD_BOUNDARY_ARN y RECOVERY_BACKUP_S3_PREFIX; BACKUP_S3_PREFIX en ambos environments de despliegue. Ver docs/runbooks/github-actions.md.
- Confirmar las suscripciones SNS por email. Una suscripción de A no suscribe automáticamente al topic de B.

La persona 1 opera AWS/GitHub. La persona 2 revisa los planes, registra tiempos UTC y conserva las evidencias. Comenzar la grabación antes de insertar el marcador de A.

## 2. Preparación en la laptop Ubuntu

Ejecutar en una terminal local. No reinstalar Terraform ni AWS CLI. Se asume que el perfil cybershield ya fue autenticado mediante el procedimiento habitual.

```bash
cd /home/bruno/projects/ucu/cloud/cybershield-academy
export AWS_PROFILE=cybershield
export AWS_DEFAULT_REGION=us-east-1
aws sts get-caller-identity
git status --short
git branch --show-current
gh auth status
```

Si STS indica credenciales expiradas, renovar la sesión antes de seguir. Si gh no está disponible, ejecutar los workflows desde GitHub → Actions; se indican los mismos inputs más adelante. No publicar credenciales ni archivos .env.

Inicializar los backends existentes NO crea recursos y NO aplica cambios:

```bash
bash scripts/tf.sh region-a init
bash scripts/tf.sh region-b init
bash scripts/tf.sh region-a output -raw application_url
bash scripts/tf.sh region-a output -raw instance_id
bash scripts/tf.sh region-b output instance_id
```

En una demostración inicial, la última salida debe ser null. Si ya existe compute en B, identificar primero qué región es el escritor: no ejecutar Deploy o Destroy a ciegas.

Guardar los valores actuales, sin usar IDs antiguos de capturas de pantalla:

```bash
INSTANCE_A=$(bash scripts/tf.sh region-a output -raw instance_id)
URL_A=$(bash scripts/tf.sh region-a output -raw application_url)
BUCKET_A=$(bash scripts/tf.sh region-a output -raw backup_bucket_name)
BUCKET_B=$(bash scripts/tf.sh region-b output -raw backup_bucket_name)
curl --fail --show-error "$URL_A/health"
```

Si A no está desplegada, lanzar Deploy desde main, revisar los planes y aprobar. Opción CLI equivalente:

```bash
gh workflow run deploy.yml --ref main
gh run list --workflow deploy.yml --limit 3
```

No continuar hasta que termine correctamente. Si el plan exige reemplazar una EC2 existente, detenerse: primero hace falta un backup verificado y un manifiesto explícito. No habilitar reemplazos sin revisar. Repetir las asignaciones INSTANCE_A, URL_A y buckets después del despliegue.

## 3. Crear un registro identificable en A y respaldarlo

Consola AWS → us-east-1 → EC2 → instancia A → Connect → Session Manager → Connect. Esto no necesita abrir SSH. Si SSM no conecta, resolver su estado y permisos antes del incidente.

Los siguientes comandos se ejecutan DENTRO DE LA SESIÓN DE A, no en la laptop. Se usa un marcador con fecha; para repetir la demo otro día, cambiar ambos marcadores de esta guía de manera consistente.

```bash
sudo -i
cd /opt/cybershield
docker compose --project-name cybershield exec -T db sh -ec \
  'exec psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1' <<'SQL'
INSERT INTO lessons (slug, title, description)
VALUES ('demo-a-20261130', 'Marcador de Region A',
        'Este registro debe recuperarse en Region B')
ON CONFLICT (slug) DO NOTHING;
SELECT slug, title, created_at FROM lessons
WHERE slug = 'demo-a-20261130';
SQL
systemctl start cybershield-backup.service
systemctl status cybershield-backup.service --no-pager
tail -n 12 /var/log/cybershield-backup.log
```

Un servicio oneshot puede quedar inactive (dead) después de terminar correctamente. Revisar el resultado de ejecución y el evento backup_uploaded; no interpretar inactive como fallo automáticamente. Copiar la URI del manifiesto .json correspondiente a ESTE backup.

Mostrar también el registro en la página de A. Guardar el resultado SQL, el slug y la URI del manifiesto. Salir de la sesión de A al terminar.

## 4. Verificar que el backup está disponible en B

Volver a la LAPTOP, a la terminal de la sección 2. Asignar MANIFEST_A reemplazando el texto de ejemplo por la URI exacta recién registrada. No usar literalmente los signos < >.

```bash
MANIFEST_A='s3://<bucket-de-A>/postgres/<manifiesto-exacto>.json'
KEY_MANIFEST=${MANIFEST_A#s3://$BUCKET_A/}
aws s3 cp "$MANIFEST_A" /tmp/cybershield-demo-manifest.json
DUMP_NAME=$(python3 -c 'import json; print(json.load(open("/tmp/cybershield-demo-manifest.json"))["dump"])')
KEY_DUMP="${KEY_MANIFEST%/*}/$DUMP_NAME"
aws s3api head-object --region us-east-1 \
  --bucket "$BUCKET_A" --key "$KEY_MANIFEST" \
  --query '[ContentLength,ReplicationStatus]'
aws s3api head-object --region us-east-1 \
  --bucket "$BUCKET_A" --key "$KEY_DUMP" \
  --query '[ContentLength,ReplicationStatus]'
aws s3api head-object --region us-east-2 \
  --bucket "$BUCKET_B" --key "$KEY_MANIFEST" \
  --query '[ContentLength,ReplicationStatus]'
aws s3api head-object --region us-east-2 \
  --bucket "$BUCKET_B" --key "$KEY_DUMP" \
  --query '[ContentLength,ReplicationStatus]'
python3 scripts/dr.py select \
  --uri "s3://$BUCKET_B/$KEY_MANIFEST" \
  --output /tmp/cybershield-demo-selection.json
```

Esperar COMPLETED para ambos objetos de A y REPLICA para ambos de B. Si hay 404 o PENDING, esperar y repetir; no declarar el incidente aún. El selector comprueba checksum, tamaño y antigüedad, y rechaza backups de más de dos horas. Su resultado debe corresponder al marcador de A que se desea recuperar.

Nota: failover.yml selecciona un backup válido desde RECOVERY_BACKUP_S3_PREFIX; no tiene input para pegar una URI. Conservar también el manifiesto que finalmente seleccione el workflow: puede ser otro backup más reciente que igualmente contenga el marcador.

## 5. Declarar el incidente y detener A

Esta acción interrumpe la aplicación. Confirmar con el compañero que el backup anterior está verificado y que se autoriza simular el fallo. En la LAPTOP:

```bash
INCIDENT_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
printf 'Incidente UTC: %s\n' "$INCIDENT_AT"
aws ec2 stop-instances --region us-east-1 \
  --instance-ids "$INSTANCE_A"
aws ec2 wait instance-stopped --region us-east-1 \
  --instance-ids "$INSTANCE_A"
curl --connect-timeout 5 --max-time 10 "$URL_A/health"
```

El curl debe fallar. El tiempo de incidente se registra antes de solicitar el stop y forma parte de la medición. Alternativa de consola: EC2 A → Instance state → Stop instance. NO usar Terminate ni Destroy para este paso. Mantener A detenida durante toda la actividad de B.

Alarma opcional: si existe cybershield-primary-unavailable apuntando a la instancia actual, con missing data = breaching y SNS confirmado, observar su transición a ALARM y guardar el email. Puede demorar varios minutos. Las alarmas originales con missing data = notBreaching no prueban esta detección. No esperar ese email para empezar a medir o ejecutar failover.

## 6. Ejecutar Failover y demostrar recuperación en B

GitHub → Actions → Failover to recovery region → Run workflow → main. Inputs exactos: primary_isolated = true; expected_slug = demo-a-20261130; incident_at = el valor UTC de la sección 5.

Comando equivalente en la LAPTOP, usando la misma terminal:

```bash
gh workflow run failover.yml --ref main \
  -f primary_isolated=true \
  -f expected_slug=demo-a-20261130 \
  -f incident_at="$INCIDENT_AT"
gh run list --workflow failover.yml --limit 3
```

Abrir la ejecución correcta. Revisar reviewed-plan-region-b y el resumen: se espera crear VPC, subnet, rutas, security group, EC2, EBS y monitoring; conservar el bucket y reutilizar el instance profile de recovery precreado. Aprobar el environment region-b con el revisor autorizado. La aprobación cuenta dentro del RTO.

Esperar a que termine la verificación automática. No anunciar B como disponible si falla cloud-init, la restauración, /health o el marcador. Una EC2 Running por sí sola no demuestra recuperación.

En la LAPTOP:

```bash
INSTANCE_B=$(bash scripts/tf.sh region-b output -raw instance_id)
URL_B=$(bash scripts/tf.sh region-b output -raw application_url)
printf 'Aplicacion recuperada: %s\n' "$URL_B"
curl --fail --show-error "$URL_B/health"
python3 scripts/dr.py smoke --region us-east-2 \
  --instance "$INSTANCE_B" --expected-slug=demo-a-20261130
```

Mostrar en Ohio (us-east-2) la nueva EC2, VPC y EBS; abrir URL_B y mostrar demo-a-20261130. Mantener A detenida. El endpoint se cambia manualmente; no hay cambio automático de DNS.

En la ejecución de GitHub → Artifacts, descargar deployment-results-region-b, con result.json, y reviewed-plan-region-b, con selection.json. Esos archivos corresponden a la medición del workflow; la verificación manual posterior no sustituye su hora de finalización.

RTO = instante de recuperación verificada menos INCIDENT_AT. Límite de edad del snapshot = INCIDENT_AT menos snapshot_not_before del backup seleccionado. Objetivos: RTO ≤ 20 minutos y edad ≤ 75 minutos. La puerta de antigüedad de dos horas es distinta del objetivo de 75 minutos. No presentar estas mediciones como cantidad exacta de transacciones perdidas.

## 7. Crear datos nuevos en B y ejecutar Failback

Consola AWS → us-east-2 → EC2 B → Connect → Session Manager. Ejecutar DENTRO DE B:

```bash
sudo -i
cd /opt/cybershield
docker compose --project-name cybershield exec -T db sh -ec \
  'exec psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1' <<'SQL'
INSERT INTO lessons (slug, title, description)
VALUES ('demo-b-20261130', 'Marcador nuevo de Region B',
        'Este registro debe volver a Region A durante failback')
ON CONFLICT (slug) DO NOTHING;
SELECT slug, title, created_at FROM lessons
WHERE slug IN ('demo-a-20261130', 'demo-b-20261130');
SQL
```

Mostrar ambos registros en B. No iniciar la EC2 antigua de A. Volver a la LAPTOP:

```bash
gh workflow run failback.yml --ref main \
  -f expected_slug=demo-b-20261130
gh run list --workflow failback.yml --limit 3
```

Alternativa UI: Actions → Failback to primary (freeze recovery writer first) → main → expected_slug = demo-b-20261130.

Revisar y aprobar las etapas en este orden: (1) region-b congela el escritor, desactiva el timer y toma un backup final; (2) region-a restaura A desde B y verifica el marcador; (3) region-b elimina su compute. A puede ser reemplazada, por lo que cambian ID e IP. El workflow ya incluye el teardown de B; NO ejecutar otro Destroy de B durante failback.

Si falla después de congelar B, no quitar el fence ni arrancar ambos servidores. Identificar primero qué región puede aceptar escrituras y seguir el runbook de recuperación.

Al finalizar correctamente, en la LAPTOP:

```bash
INSTANCE_A=$(bash scripts/tf.sh region-a output -raw instance_id)
URL_A=$(bash scripts/tf.sh region-a output -raw application_url)
curl --fail --show-error "$URL_A/health"
python3 scripts/dr.py smoke --region us-east-1 \
  --instance "$INSTANCE_A" --expected-slug=demo-b-20261130
bash scripts/tf.sh region-b output instance_id
```

Mostrar demo-b-20261130 en A y confirmar null para compute de B. Conservar deployment-results-region-a y la ejecución completa de failback.

## 8. Backup final, limpieza y evidencias

Antes de quitar A, tomar un backup final desde Session Manager EN LA NUEVA A:

```bash
sudo -i
systemctl start cybershield-backup.service
systemctl status cybershield-backup.service --no-pager
tail -n 12 /var/log/cybershield-backup.log
```

Registrar el manifiesto final y repetir la verificación de objetos de la sección 4 con esa URI; esperar su réplica. Guardar también el ID de EBS ANTES de eliminar la instancia. En la LAPTOP:

```bash
aws ec2 describe-instances --region us-east-1 \
  --instance-ids "$INSTANCE_A" \
  --query 'Reservations[].Instances[].BlockDeviceMappings[].Ebs.VolumeId'
gh workflow run destroy.yml --ref main -f region_key=region-a
gh run list --workflow destroy.yml --limit 3
```

Alternativa UI: Destroy demo compute (preserve backups and state) → main → region-a. Revisar el plan y aprobar solamente tras verificar el backup final. Este workflow elimina compute y recursos asociados; conserva backups, replicación y estado. EBS raíz se elimina al terminar su EC2.

Comprobar que no queden instancias del proyecto activas ni detenidas:

```bash
for region in us-east-1 us-east-2; do
  aws ec2 describe-instances --region "$region" \
    --filters 'Name=tag:Name,Values=cybershield-primary-app,cybershield-recovery-app' \
      'Name=instance-state-name,Values=pending,running,stopping,stopped' \
    --query 'Reservations[].Instances[].[InstanceId,State.Name]' --output table
  aws ec2 describe-volumes --region "$region" \
    --filters 'Name=tag:Name,Values=cybershield-primary-root,cybershield-recovery-root' \
    --query 'Volumes[].[VolumeId,State]' --output table
done
```

Ambas consultas deben quedar sin recursos de la demo. Confirmar también los IDs de volúmenes anotados en la consola. No borrar buckets ni estados como parte de esta prueba. Una alarma o suscripción creada manualmente puede permanecer fuera de Terraform; registrarla para su gestión posterior.

Evidencia mínima: video, URL de A y B, marcadores SQL, incident_at, manifiesto seleccionado y checksum, result.json de failover, resultados de failback, aprobaciones/planes, email e historial de alarma si se prueba, y capturas EC2/EBS después de la limpieza. No incluir contraseñas, dumps ni planes sensibles en evidencia pública.

## 9. Diagnóstico rápido y límites

- Missing expression para allowed_http_cidrs: ALLOWED_HTTP_CIDRS falta o está vacío. Usar una lista JSON de CIDRs reales y revisar overrides por environment.
- Could not load credentials / AccessDenied: revisar OIDC, rol, trust policy y región del environment. No introducir access keys permanentes como atajo.
- /health funciona por SSM pero no en el navegador: revisar la IP pública del cliente en ALLOWED_HTTP_CIDRS y usar la URL nueva después de cada reemplazo.
- No llega email: confirmar región, topic, suscripción Confirmed, acciones de la alarma y transición a ALARM. Publicar un mensaje SNS prueba entrega, no una detección real.
- Insufficient data en la alarma nueva: revisar InstanceId actual, período y missing data. Tras reemplazar A, una alarma manual puede seguir apuntando a la EC2 antigua.
- No hay backup completo o tiene más de dos horas: no forzar recuperación ni omitir checksum. Resolver backup/replicación y preparar otra prueba.
- Failback fallido: mantener el fence; no levantar ambos escritores. Revisar docs/runbooks/disaster-recovery.md.
- Deploy después de un failover incompleto o con B activo puede proponer quitar compute de B, porque sus valores normales tienen enable_compute=false. Revisar el estado antes de ejecutarlo.

Esta guía se contrastó con los archivos locales failover.yml, failback.yml, deploy.yml, destroy.yml, terraform-operation.yml, scripts/dr.py, scripts/tf.sh y app/database/init.sql. No certifica el estado actual de AWS ni una ejecución exitosa. El mínimo flujo de demostración requiere ejecuciones reales y evidencias, no solo código existente.
