import { NgModule } from '@angular/core';
import { RouterModule } from '@angular/router';

@NgModule({
  imports: [
    RouterModule.forChild([
      {
        path: 'audits',
        loadChildren: () => import('./audits/audits.module').then(m => m.AuditsModule),
      },
      {
        path: 'ledger',
        loadChildren: () => import('./ledger/ledger.module').then(m => m.LedgerModule),
      },
    ]),
  ],
})
export class ReportsRoutingModule {}
