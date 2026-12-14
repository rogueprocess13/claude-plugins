import { Routes } from '@angular/router';
import { Authority } from 'app/shared/constants/authority.constants';

export const ledgerRoute: Routes = [
  { path: '', component: LedgerComponent, data: { authorities: [Authority.ADMIN] } },
  { path: ':id/edit', component: LedgerUpdateComponent },
];
