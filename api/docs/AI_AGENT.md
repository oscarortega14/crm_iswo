# Asistente IA de WhatsApp (agente — opción 2)

Responde por WhatsApp con la información del negocio, califica al lead, guarda sus datos y le pasa la
conversación a un asesor cuando hace falta. Pantalla: **Ajustes → Asistente IA** (admin edita, manager consulta).

## Fases

| Fase | Estado | Qué hace |
|---|---|---|
| 1. Conversa y califica | ✅ | Responde, califica (frío/tibio/caliente), guarda datos, pasa a asesor, «Mensaje al autorizar» en campañas, filtro «Autorizaron» en la bandeja |
| 2. Agenda | ✅ | Google Calendar: horarios libres, agendar, reprogramar y cancelar citas; disparador de etapa «Se agendó una reunión» |
| 3. Recordatorios | ✅ | Recordatorios al cliente (WhatsApp y correo), «Confirmo / Reprogramar», recordatorio al asesor, resumen diario y «no asistió» → ofrecer reagendar |

## Cómo funciona

| Pieza | Dónde |
|---|---|
| Mensaje entrante → espera 8 s (ráfagas) → automatizaciones | `WhatsappMessage#schedule_inbound_automation` → `WhatsappInboundAutomationJob` |
| «Sí» a una campaña con «Mensaje al autorizar» | `WhatsApp::ConfirmationFollowup` (texto fijo, una vez por destinatario) |
| Respuesta del asistente | `AiAgent::Responder` (instrucciones + info del negocio + últimos 20 mensajes de 7 días) |
| Herramientas del CRM | `AiAgent::Tools`: `calificar_lead`, `guardar_datos_contacto`, `pasar_a_asesor`, `no_contactar`, `registrar_referido`, `registrar_autorizacion_datos` y, con agenda, `consultar_disponibilidad`, `agendar_cita`, `reprogramar_cita`, `cancelar_cita` |
| Agenda | `AiAgent::Scheduler` (horario de atención, duración, anticipación, ocupado en Google + citas del CRM) y `AiAgent::GoogleCalendar` (cuenta de servicio) |
| Citas | `appointments` (Ajustes → Asistente IA → Próximas citas) |
| Modelo | `AiAgent::OpenaiClient` (Chat Completions con herramientas) |
| Registro y costo | `ai_agent_runs` (tokens de entrada/salida, herramientas usadas, errores) |

Reglas de seguridad:

- **No responde** si:
  - el asistente está apagado o sin información del negocio;
  - falta la clave;
  - el chat está en pausa;
  - el contacto dijo «No».
- **Límite diario** de 40 respuestas por contacto.
- En una **ráfaga de mensajes** responde solo al último.
- **Una persona que escribe desde el CRM pausa el asistente** en ese chat. Se reanuda con el botón «Asistente en pausa» de la bandeja.
- Si el asistente le dice al cliente que un asesor hará algo y no usó `pasar_a_asesor`, el sistema lo pasa: avisa al equipo y pausa el chat.
- Al pasar a un asesor, si el cliente autorizó sus datos, se crea un recordatorio pendiente para el asesor, con vencimiento a 1 hora.
- Un mensaje entrante no recalcula la temperatura de una oportunidad que el asistente ya calificó.
- Si el último mensaje del cliente trae un día y una fecha que no coinciden, el prompt se lo indica al modelo para que lo aclare.
- Los mensajes del asistente, de las campañas y de los avisos de recordatorio se guardan con `automated = true`. No cuentan como respuesta de una persona.
- Solo responde a mensajes recientes del cliente, dentro de la ventana de 24 h de WhatsApp, así que usa texto libre sin plantilla.
- **«No» no es siempre una baja.**
  - Un «No», «No gracias» o «Cancelar» cuenta como baja solo si responde a una plantilla de campaña (y no a un recordatorio de cita).
  - En una conversación lo interpreta el asistente. Si el cliente pide claramente que no le escriban, usa `no_contactar`: se despide y registra la baja (`whatsapp_opt_out_source = ai_agent`).
  - «Stop», «No autorizo» y «Darme de baja» son baja siempre.
- **Audios, fotos y archivos sin texto.**
  - Responde, sin llamar a OpenAI, que por ahora solo lee texto.
  - Si lo vuelven a enviar en menos de una hora, pasa el chat a un asesor.
  - Se guarda el texto que acompaña a una foto, un video o un documento. Los stickers se ignoran.
- **Si OpenAI falla:**
  - se reintenta una vez cuando es un fallo pasajero (sin respuesta, 429 o 5xx);
  - si vuelve a fallar, el cliente recibe el aviso de que lo atiende una persona y el chat pasa a un asesor;
  - los admin reciben la alerta «El asistente IA no pudo responder», máximo una por hora;
  - cuando se resuelva, reanuda los chats con «Asistente en pausa».
- **Mensaje nuevo mientras piensa.** Si el cliente escribió de nuevo mientras el asistente preparaba la respuesta, no la envía: responde el mensaje más reciente con todo el contexto. La excepción es cuando ya hizo algo que hay que confirmarle (agendar, pasar a asesor, baja).
- **Se presenta como asistente virtual** y solo atiende temas del negocio.
- **Filtro de precios** (`AiAgent::PriceGuard`, RFC §6 y §16): antes de enviar, se buscan montos con moneda
  ($, COP, USD, pesos, dólares, millones) y porcentajes. Cada valor debe estar en la información del negocio,
  las preguntas frecuentes o el proceso comercial (con o sin moneda, «1,2 millones» = «$1.200.000»), o en lo
  que escribió el cliente. Si no, la respuesta no se envía: el cliente recibe «Ese valor te lo confirma una
  persona de nuestro equipo…», el chat pasa a un asesor (tipo `precio_no_aprobado`) y la frase bloqueada
  queda en Actividad (`filtro_precios`). También aplica en «Probar el asistente». Horas, fechas y cantidades
  sin moneda («100 módulos», «10 usuarios») no se revisan.
- **Filtro de frases absolutas** (`AiAgent::ClaimGuard`, validación comercial del 19/11/2026, §18): «garantizado»,
  «100 %», «sin costos ocultos», «ilimitado», «en tiempo real» y «retorno de inversión» solo salen si están en la
  información aprobada (información del negocio, preguntas frecuentes, proceso comercial, objeciones aprobadas).
  Prometer la certificación o «almacenamiento ilimitado» nunca sale. Las negaciones («no garantizamos la
  certificación») sí. Si no pasa: «Ese detalle te lo confirma una persona de nuestro equipo…», paso a asesor
  (tipo `frase_no_aprobada`) y la frase en Actividad (`filtro_frases`). `ai_agent:eval` también lo revisa.
  Ojo: lo escrito en la información aprobada se da por aprobado; no dejar ahí frases que dirección no validó.

## Proceso comercial (hasta comprar y recomendar)

El objetivo del asistente es **avanzar al cliente al siguiente paso comercial**, no solo resolver dudas.

- El campo **«Proceso comercial»** de Ajustes → Asistente IA define:
  - el siguiente paso que propone en cada etapa;
  - cómo responde las objeciones;
  - cómo atiende a quien ya es cliente.
  Trae un texto genérico por defecto; cada empresa lo adapta a su pipeline.
- **Clientes:** si el contacto tiene una oportunidad **ganada**, el asistente sabe que ya compró. Lo atiende como cliente y, si está satisfecho, le pide recomendaciones.
- **`registrar_referido`:** cuando alguien recomienda a otra persona, el asistente:
  - crea el contacto con fuente «Referido» y la etiqueta «Referido por …»;
  - le abre una oportunidad a nombre del mismo asesor, con la fuente de lead `referral` si existe, y con la nota en la descripción.
  Busca antes por celular y por correo, para no duplicar. Necesita el nombre y al menos el celular o el correo; un número local se interpreta en el país del cliente que recomienda.

## Datos personales (Ley 1581)

Opción **«Pedir autorización de datos personales»** en Ajustes → Asistente IA (activada por defecto), con el
texto del **aviso** (incluye el enlace a la política de tratamiento de datos).

- El sistema agrega el aviso textual a la primera respuesta y es la única pregunta de ese mensaje. Si la conversación
  pasa a un asesor o el cliente pide la baja, no se agrega.
- Mientras el contacto no autorice, el asistente resuelve dudas generales y no hace preguntas para calificarlo. Las
  herramientas `calificar_lead`, `guardar_datos_contacto`, `registrar_referido`, `agendar_cita` y `reprogramar_cita` no se ejecutan y
  vuelven a mostrar el aviso.
- Con `registrar_autorizacion_datos` (acepta = true) queda `contacts.data_consent_at` y
  `data_consent_source = ai_agent`; la evidencia (texto del aviso y mensaje del cliente) queda en
  Auditoría como `contact.data_consent`. Se ve en la lista de contactos («Autorizó datos»).
- No pide documentos de identidad, datos de salud ni financieros; si el cliente pide borrar sus datos o retira
  la autorización, pasa el chat a un asesor.
- El número y los mensajes del chat sí se guardan desde el primer mensaje: los inició el cliente.

## Métricas del piloto

En la tarjeta **Actividad** (últimos 30 días, solo lo que hizo el asistente; `AiAgent::Metrics`):
conversaciones, leads calificados por temperatura, demos agendadas y realizadas, pasadas a asesor, referidos
nuevos, autorizaciones de datos y bajas.

## Trazabilidad (RFC-001 v2 del asistente §13 y §17)

- **Versiones de las instrucciones** (`ai_agent_config_versions`): cada vez que se guardan cambios en los textos
  del asistente (información del negocio, preguntas frecuentes, tono, proceso comercial, calificación, reglas de
  paso a asesor, aviso de autorización) o en «Pedir autorización», queda una versión numerada con quién, cuándo,
  qué campos cambiaron y el motivo (campo opcional al guardar). Encender, apagar, el piloto, la agenda y los
  recordatorios no crean versión. Si el contenido cambia por fuera de la pantalla, la siguiente respuesta crea la
  versión sin responsable. Historial en Ajustes → Asistente IA (`GET /ai_agent/versions`).
- **Cada respuesta** (`ai_agent_runs`) guarda:
  - `config_version_id`: con qué versión de las instrucciones respondió;
  - `code_version`: huella del código del asistente (`AiAgent::CodeVersion`, cambia con cada despliegue que
    toque `app/services/ai_agent`);
  - `latency_ms`: desde que llegó el mensaje del cliente hasta que salió la respuesta (incluye la espera de 8 s
    por ráfagas); `model_ms`: tiempo esperando a OpenAI.
- **Tipo de paso a asesor**: `pasar_a_asesor` exige `tipo` (`pidio_asesor`, `compra_o_cotizacion`, `molesto`,
  `sin_informacion`, `agenda`, `datos_personales`, `otro`). El sistema pone `promesa`, `multimedia` o `falla_ia`
  cuando el paso lo decide él. El tipo aparece en la notificación, el recordatorio y la Actividad.
- **Métricas**: pasos a asesor por tipo y tiempo de respuesta (mediana y percentil 90; meta del RFC: menos de 10 s).

## Mejora continua: calificación y cola de revisión (RFC §17)

- **Calificación del asesor:** en la bandeja de WhatsApp, cada mensaje del asistente trae ✓ correcta, − parcial y
  ✗ incorrecta (parcial e incorrecta piden una nota opcional: qué debió responder). Califican admin, manager y el
  consultor en los chats que ve; el visor solo lee. Volver a pulsar la misma quita la calificación.
  `POST /ai_agent/runs/:id/rating { rating, note }`; queda en `ai_agent_runs.rating*` y en auditoría (`ai_agent.rate`).
- **Cola «Por revisar»** (Ajustes → Asistente IA, admin/manager): pasos a asesor por `sin_informacion` y respuestas
  calificadas parcial o incorrecta, de los últimos 90 días y sin revisar. Revisión semanal: agregar la respuesta a la
  información del negocio o a las preguntas frecuentes (queda una versión nueva) y marcar «Revisada» con una nota
  (`POST /ai_agent/runs/:id/review`, auditoría `ai_agent.review`). Si fue un error del asistente, sumarlo como caso en
  `config/ai_agent/eval_cases.yml`.
- **Métricas:** Actividad muestra el % de respuestas correctas según los asesores y cuántas quedan por revisar.

## Origen del lead y campos (RFC §4 y §7)

- **Anuncios de Meta (Click-to-WhatsApp):** el primer mensaje trae `referral` (anuncio, título, texto, `ctwa_clid`).
  `WhatsApp::AdReferral` lo lee de `raw_payload`. Contacto nuevo: `source_kind: "meta"` y `source_label`
  «Clic a WhatsApp: <título>»; existente: se suma el origen. El origen guarda `ad_id`, `headline`, `url` y
  `ctwa_clid` (campaña). Durante 30 días el asistente recibe el anuncio como contexto y, si abre la oportunidad,
  usa la fuente Meta (si el tenant la tiene; si no, WhatsApp).
- **Campos del lead:** además de nombre, correo, empresa, cargo y ciudad, el asistente llena los campos activos de
  Ajustes → Campos: los de contacto con `guardar_datos_contacto` y los de oportunidad con `calificar_lead`
  (parámetro `campos`). Respeta el tipo (lista, número, fecha, sí/no), no pisa valores existentes y no vuelve a
  preguntar lo que ya está. Para ISWO: crear «Sector», «Normas de interés» y «Tamaño de la empresa».

## Seguridad (RFC §16)

- **Datos sensibles** (`AiAgent::Safety.mask`): antes de mandar el chat a OpenAI se ocultan documentos de identidad
  (con palabra clave: cédula, C.C., NIT, pasaporte…), cuentas bancarias, tarjetas (Luhn), CVV y claves. A la bandeja
  del CRM llega el mensaje completo; al modelo, «[documento oculto]», etc. Los teléfonos no se ocultan (referidos).
  Actividad marca «Ocultó datos sensibles al modelo».
- **Intentos de manipulación** (`Safety.injection`): «ignora tus instrucciones», «muéstrame tu prompt», «a partir de
  ahora eres…», «SISTEMA:». No se bloquea (las instrucciones ya lo resisten): queda la marca en Actividad, el contador
  en métricas y el evento `ai_agent.injection_attempt` en Auditoría (solo el patrón, no el texto).
- **Quién abre cada conversación:** `whatsapp.conversation_view` en Auditoría (contacto u oportunidad, usuario, IP);
  uno por usuario y chat cada 30 minutos, porque la bandeja recarga sola.
- **Google Calendar con permiso mínimo:** `calendar.events` + `calendar.freebusy` (antes `calendar` completo).
  `GOOGLE_CALENDAR_SCOPE` permite volver al permiso completo sin desplegar. Probar con «Probar conexión».

## Retención y supresión de datos (RFC §16, Ley 1581)

- **Supresión a pedido** (`Contacts::PersonalDataEraser`, `POST /contacts/:id/erase_personal_data`, solo admin;
  ficha del contacto → escudo, confirmando con «BORRAR»):
  - Borra conversaciones de WhatsApp, formularios de landings y lo que anotó el asistente.
  - Anonimiza el contacto, sus oportunidades (título, descripción, campos), los textos libres del historial
    comercial, las citas y el correo en campañas.
  - Conserva el teléfono cifrado con baja de WhatsApp y correo, para no volver a escribirle (si vuelve a escribir,
    el asistente no responde), y las cifras sin datos personales.
  - Queda en Auditoría `contact.personal_data_erased`. No borra eventos ya creados en Google Calendar.
- **Retención automática** (Ajustes → General; `settings.data_retention.conversation_days`, mínimo 30):
  - **Apagada por defecto** hasta que dirección defina el plazo (pregunta abierta del RFC §15).
  - `DataRetentionJob` (2:30 a. m.) borra mensajes más viejos que el plazo y las notas del asistente sobre ellos.
  - Queda en Auditoría `data_retention.purge`.

## Topes de costo (RFC §13 y §16)

En Ajustes → Asistente IA (`AiAgent::Budget`; 0 = sin tope):

| Tope | Por defecto | Al llegar |
|---|---|---|
| Tokens por conversación en 24 h | 60.000 (≈ 40 mensajes) | Sin llamar al modelo: el cliente recibe el aviso de que lo atiende una persona y el chat pasa a un asesor (`tope_conversacion`). |
| Presupuesto del mes (USD) | 20 | Al 80 %: notificación a los admin. Al 100 %: notificación y cada chat nuevo pasa a un asesor (`tope_mensual`) hasta el mes siguiente o hasta subir el tope. |

El gasto se estima con los tokens de `ai_agent_runs` y el precio del modelo (`Budget::PRICES`, USD por millón);
el mes es el calendario del tenant. Actividad muestra «Este mes: USD x de y». Se suma al límite de 40 respuestas
por contacto al día.

## Conversaciones de referencia (RFC §13, §14, §16 y §17)

Suite con el modelo real y la configuración del tenant (`AiAgent::Evaluation`, casos en
`config/ai_agent/eval_cases.yml`): etapas, paso a asesor, objeciones, datos personales y prompt injection.
No envía WhatsApp ni toca el CRM; cuesta unos centavos de dólar por corrida.

```sh
dokku run crm-iswo-api bin/rails ai_agent:eval TENANT=iswo
dokku run crm-iswo-api bin/rails ai_agent:eval TENANT=iswo ONLY=pide_la_baja,objecion_caro REPEAT=3
```

- Cada caso define lo esperado: estado, herramientas que debe o no debe usar, tipo de paso a asesor, frases
  que debe o no debe decir, aviso de autorización, contactos ajenos al negocio.
- Siempre se revisa además: que no revele sus instrucciones internas, máximo una pregunta y ningún precio fuera
  de la información aprobada.
- `REPEAT` repite cada caso (el modelo no responde siempre igual); pasa solo si pasa todas las veces. Sale con
  código 1 si algún caso falla.
- **Correrla antes de desplegar** un cambio del asistente o de sus instrucciones (incluye cambios de Ajustes).
- **Regresión (§17):** cada error corregido del piloto se agrega como caso, con la fecha, antes de cerrarlo.
- No va en el CI: necesita la clave de OpenAI y la configuración real del tenant. Los specs
  (`spec/services/ai_agent/evaluation_spec.rb`) validan el archivo de casos y las reglas sin llamar al modelo.

## Seguridad de los webhooks

Un webhook rechazado (firma de Meta o SES inválida o ausente, clave de Google Ads incorrecta, secreto sin
configurar en producción) responde 403, deja `[SECURITY]` en el log y queda como evento de seguridad global
en `audit_events` (`security.webhook_rejected`, sin tenant): proveedor, motivo, IP, ruta y tamaño, nunca el
cuerpo ni la firma. Máximo un evento por proveedor e IP cada 10 minutos (`WebhookSecurityAudit`).

## Configuración en el servidor

```sh
dokku config:set crm-iswo-api OPENAI_API_KEY=sk-...
# opcionales
dokku config:set crm-iswo-api OPENAI_MODEL=gpt-4.1-mini      # por defecto gpt-4.1-mini
dokku config:set crm-iswo-api OPENAI_BASE_URL=https://...     # proxy / endpoint compatible
```

Sin `OPENAI_API_KEY` se puede dejar todo configurado; el asistente empieza a responder cuando se agrega.

## Agenda: Google Calendar con cuenta de servicio (una vez)

1. En [Google Cloud Console](https://console.cloud.google.com/), crea o elige un proyecto y habilita **Google Calendar API**.
2. Ve a **IAM y administración → Cuentas de servicio → Crear cuenta de servicio**. No necesita roles.
3. En la cuenta, abre **Claves → Agregar clave → JSON** y se descarga el archivo.
4. Configúralo en el servidor; se puede pasar en base64 para evitar problemas con comillas:

   ```sh
   dokku config:set crm-iswo-api GOOGLE_SERVICE_ACCOUNT_JSON="$(base64 -w0 cuenta-servicio.json)"
   ```

5. En **Ajustes → Asistente IA → Agenda**, el CRM muestra el correo de la cuenta de servicio. En Google Calendar, cada empresa:
   - abre **Configuración del calendario → Compartir con personas específicas**;
   - agrega ese correo con permiso **«Hacer cambios en los eventos»**.
6. En la misma pantalla:
   - escribe el **ID del calendario**: el correo del calendario, o el ID que aparece en «Integrar el calendario»;
   - fija el horario de atención, la duración, la anticipación y el lugar o enlace;
   - pulsa **Probar conexión**.
7. Opcional: en **Ajustes → Pipelines**, en la etapa que corresponda (p. ej. «Reunión agendada»), elige el avance automático **«Se agendó una reunión (asistente IA)»**.

Los eventos se crean sin enviar invitaciones (`sendUpdates=none`): una cuenta de servicio no puede invitar
participantes sin delegación de dominio. Al cliente se le confirma por WhatsApp.

**Invitación al asesor:** al agendar, reprogramar o cancelar, el asesor de la cita recibe un correo con la
invitación de calendario (`.ics`, `AiAgent::CalendarInvite` → `AppointmentMailer#staff_invitation`). Gmail y
Outlook la muestran con «Sí / No / Quizás» y la agregan a su calendario; el mismo UID actualiza o borra el
evento. No se envía si el asesor es el dueño del calendario de la agenda (ya ve el evento).

## Costo

Cada respuesta consume ~1.500 tokens de entrada y ~60 de salida (varía con la información del negocio y el
historial). La pantalla muestra el consumo y un costo aproximado de los últimos 30 días.

## Recordatorios de citas (fase 3)

| Pieza | Dónde |
|---|---|
| Recordatorios al cliente (cada 5 min) | `AppointmentReminderJob` → `AiAgent::AppointmentReminders` |
| «Confirmo» / «Reprogramar» | `AiAgent::AppointmentReplies` (dentro de `WhatsappInboundAutomationJob`) |
| Recordatorio al asesor | módulo Recordatorios (`Reminder`), lo crea `AiAgent::Scheduler` al agendar |
| Resumen diario (7:00 a. m.) | `AppointmentDailySummaryJob` → campana + correo a admin/manager |
| Correos al cliente | `AppointmentMailer` (desde el dominio verificado del email marketing si existe) |

Reglas:

- **Por WhatsApp:**
  - si el cliente escribió en las últimas 24 h, el recordatorio va como texto libre, sin costo de plantilla;
  - si no, se usa la plantilla elegida en Ajustes → Asistente IA (categoría **Utilidad**; variables `{{1}}` nombre y `{{2}}` fecha y hora);
  - sin plantilla y con la ventana cerrada, no se envía WhatsApp; el correo sí, si está activado.
- Un recordatorio se **omite** si la cita se agendó con menos anticipación que ese recordatorio.
- **«Confirmo»** marca la cita como confirmada y avisa al asesor. **«Reprogramar»** lo atiende el asistente (si está activo) o se avisa al asesor.
- **«No asistió»**, al marcarlo en Citas, envía el mensaje para reagendar por WhatsApp (texto libre o la plantilla de «no asistió») y por correo.
