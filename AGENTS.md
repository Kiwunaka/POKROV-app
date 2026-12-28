# POKROV-app · main

- Check Git status and scoped diff first. Search known symbols in the affected package or host. For uncertain ownership use one row of [the package map](docs/architecture/folder-structure.md) or `python ../VPN/scripts/context.py connection` in sibling checkouts. Use `--lsp references PATH:LINE:NAME` for typed references. Read only the function, test and contract section needed. Check target AGENTS.md when crossing directories or repos.
- `packages/app_ui` owns presentation, `app_shell` state and actions, `runtime_engine` native bindings. `apps/` owns hosts. Android and Windows are public, Apple hosts are readiness work. Platform (VPN) owns shared APIs and release state. POKROV-core owns runtime. Check [runtime selection](scripts/README.md#runtime-selection) for actual artifacts and overrides.
- Queue only: `C:/Users/kiwun/Downloads/POKROV_RELEASE_2026-11.md`, ≤40 open lines, remove closed items. Leave the 2026-10-13 known problems and 2026-09-24 plan archives unread and untouched.

## Экран защиты

- Для правок интерфейса открой нужный раздел [дизайн-системы клиента](DESIGN.md) и [указатель клиентской документации](docs/design/DESIGN.md). Используй существующие элементы `packages/app_ui`, шрифты и характер движения POKROV.
- Человек должен сразу видеть, действует ли защита и что можно сделать сейчас. Оставь одно главное действие. Различай подключение, подтверждённое соединение и ошибку текстом и формой. Анимация следует за состоянием туннеля. До подтверждения не показывай успех.
- Проверь затронутый сценарий на целевой платформе. На телефоне проверь крупный текст и длинные названия, на Windows — изменение ширины, на ТВ — фокус и возврат пультом. Посмотри переходы между состояниями. Исправь скачки интерфейса и непонятные паузы.

## Delivery and safety

- Run `flutter analyze` and focused tests per affected package, including Core replacement, tunnel/WARP lifecycle and privileges. Check affected Gradle or Windows packaging and required release checks. Build changed packages as needed.
- Preserve unrelated work. Deliver on main, merge and remove short branches after checks. Only main and current branch, ≤1 extra worktree. No force-push to main, hard reset or blanket restore. No paid features or Actions/PR/signature/LFS gates.
- Owner approval required for publication, deleting data or folders, spending, prices and tariffs. Put packages and Core libraries in Kiwunaka/pokrov Releases, never Git/LFS. Keep candidates through approval, publication, live delivery checks and rollback confirmation. Record acceptance in Git history.
- Only POKROV-owned repos, servers and devices. Never expose or commit secrets, signing material, profiles or customer data. Preserve secure storage. Never log sessions or auth.
- Android only on physical HONOR via ADB, never emulators. VMs only for Windows via hypervisor API and saved guest access. Owner permission for desktop control. Signing, store and device checks by owner or on owner device, never simulated.
- Report in ≤10 plain lines including user impact, main, platforms checked and release delivery.
