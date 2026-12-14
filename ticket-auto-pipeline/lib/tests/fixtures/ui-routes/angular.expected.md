# UI Routes — angular

Built by `prescan-ui-routes.sh` from this repo's Angular route files, with no model call, on every prescan. It lists the pages the code declares and the authorities each needs; routes built at run time are not listed. Use it to learn that a page exists, and the navigation hints to learn how to reach it by clicks.

## Routes

| Path | Component | Authorities | Source |
|------|-----------|-------------|--------|
| / | HomeComponent | - | src/main/webapp/app/app.routes.ts |
| / | NavbarComponent (outlet: navbar) | - | src/main/webapp/jh/layouts/navbar.route.ts |
| /** | error.component | - | src/main/webapp/app/app.routes.ts |
| /** | redirect to /404 | - | src/main/webapp/jh/layouts/error.route.ts |
| /account/settings | SettingsComponent | ROLE_USER | src/main/webapp/jh/account/settings/settings.route.ts |
| /admin/health | health.component | ROLE_ADMIN | src/main/webapp/app/admin/admin.routes.ts |
| /admin/legacy/audits | AuditsComponent | ROLE_AUDITOR | src/main/webapp/app/admin/legacy/legacy-routing.module.ts |
| /admin/user-management | UserManagementComponent | ROLE_ADMIN | src/main/webapp/app/admin/user-management/user-management.route.ts |
| /admin/user-management/:login/edit | UserManagementUpdateComponent | ROLE_ADMIN, ROLE_USER_EDITOR | src/main/webapp/app/admin/user-management/user-management.route.ts |
| /admin/user-management/:login/view | UserManagementDetailComponent | ROLE_ADMIN | src/main/webapp/app/admin/user-management/user-management.route.ts |
| /eager-page | EagerComponent | - | src/main/webapp/jh/eager/eager.module.ts |
| /error | ErrorComponent | - | src/main/webapp/jh/layouts/error.route.ts |
| /invoice | InvoiceComponent | ROLE_ACCOUNTANT | src/main/webapp/app/entities/invoice/invoice.routes.ts |
| /invoice/:id | InvoiceDetailComponent | ROLE_ACCOUNTANT | src/main/webapp/app/entities/invoice/invoice.routes.ts |
| /invoice/:id | redirect to summary | ROLE_ACCOUNTANT | src/main/webapp/app/entities/invoice/invoice.routes.ts |
| /invoice/:id/lines | InvoiceLinesComponent | ROLE_ACCOUNTANT | src/main/webapp/app/entities/invoice/invoice.routes.ts |
| /invoice/:id/summary | InvoiceSummaryComponent | ROLE_ACCOUNTANT, ROLE_AUDITOR | src/main/webapp/app/entities/invoice/invoice.routes.ts |
| /login | LoginComponent | - | src/main/webapp/app/app.routes.ts |
| /old-home | redirect to / | - | src/main/webapp/app/app.routes.ts |
| /reports/audits | AuditsComponent | ROLE_USER | src/main/webapp/jh/reports/audits/audits.route.ts |
| /reports/ledger | LedgerComponent | ROLE_ADMIN | src/main/webapp/jh/reports/ledger/ledger.route.ts |
| /reports/ledger/:id/edit | LedgerUpdateComponent | ROLE_USER | src/main/webapp/jh/reports/ledger/ledger.route.ts |
| /welcome | WelcomeComponent | - | src/main/webapp/app/home/home-routing.module.ts |
