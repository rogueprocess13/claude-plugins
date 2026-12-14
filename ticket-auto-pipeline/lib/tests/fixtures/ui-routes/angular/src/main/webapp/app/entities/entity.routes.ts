import { Routes } from '@angular/router';

const routes: Routes = [
  {
    path: 'invoice',
    data: { pageTitle: 'invoice.home.title' },
    loadChildren: () => import('./invoice/invoice.routes'),
  },
];

export default routes;
