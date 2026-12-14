# In-app support

## Conversations

Help, topic shortcuts and recovery open an unsent draft. The user can also open a numbered case from My requests or a reply notification. A new question always creates a separate thread. A selected thread keeps its own messages, status and attachments. A closed question can be reopened under its original number.

The application uses the account session for these operations.

- GET /api/tickets lists the user's open and resolved requests. GET /api/tickets/{id} reads one conversation. The controller polls the selected thread in the foreground and discards a late read when a newer reply has arrived.
- POST /api/tickets creates a question. POST /api/tickets/{id}/messages continues a specific conversation. Both use a stable client_message_id for each submitted message.
- POST /api/tickets/{id}/close and /reopen change the status. The history remains in POKROV.
- The server provides the author, status and proposed action. Personal answers about access, payments, bonuses and device capacity use account facts.

## Consent

The diagnostic preview lists the platform, client version, route mode, connection state and results of connection, network, DNS and egress checks. When present it includes a public error code. Sending this preview to the assistant requires a separate button press. A question can be sent without technical data. Profiles, tokens, credentials, private links, traffic contents and browsing history stay out of the preview.

Calling a specialist requests a draft with POST /api/tickets/{id}/summary. The user can edit or cancel it. The messages endpoint receives the confirmed text with request_operator and expected_version. A changed conversation requires another review. The handoff excludes the assistant's diagnostic attachment. A direct message to a specialist can include a separate user-selected diagnostic report.

An action in a reply shows its effect and asks for confirmation. POST /api/tickets/{id}/actions/{action_id} accepts confirm or cancel. If verification is required, the client uses a separate field and submits the confirmation directly to the action endpoint. The code stays out of the transcript and delivery queue.

## Delivery and service status

The app stores submitted messages in secure storage until the server confirms the ticket number. It binds retries to the original account and installation. Pending messages can be cancelled in the chat or the request list. Retrying after a lost response uses the original message ID. Unsent drafts stay local.

GET /api/client/incidents provides the current status, recovery notices and compensation details. Cached results are marked with the last check time when a refresh fails. POST /api/client/incidents/{id}/watch requests one recovery notice. A support request about an incident starts from a separate editable draft.

The implementation lives in packages/app_shell/lib/src/features/support. The shared Help and chat layouts live in packages/app_ui/lib/src.
