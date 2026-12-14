import { Routes } from '@angular/router';

import { UserRouteAccessService } from 'app/core/auth/user-route-access.service';
import { ASC } from 'app/config/navigation.constants';
import { InvoiceComponent } from './list/invoice.component';
import { InvoiceDetailComponent } from './detail/invoice-detail.component';

const invoiceRoute: Routes = [
  {
    path: '',
    component: InvoiceComponent,
    data: {
      defaultSort: `id,${ASC}`,
      authorities: ["ROLE_ACCOUNTANT"],
    },
    canActivate: [UserRouteAccessService],
  },
  {
    path: ':id',
    component: InvoiceDetailComponent,
    children: [
      { path: '', redirectTo: 'summary', pathMatch: 'full' },
      { path: 'summary', component: InvoiceSummaryComponent, data: { authorities: ['ROLE_ACCOUNTANT', 'ROLE_AUDITOR'] } },
      { path: 'lines', component: InvoiceLinesComponent },
    ],
    data: { authorities: ['ROLE_ACCOUNTANT'] },
  },
];

export default invoiceRoute;
