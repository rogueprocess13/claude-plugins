import { Routes } from '@angular/router';

export const errorRoute: Routes = [
  { path: 'error', component: ErrorComponent, data: { authorities: [], pageTitle: 'error.title' } },
  { path: '**', redirectTo: '/404' },
];
