import { NgModule } from '@angular/core';
import { RouterModule } from '@angular/router';
import { errorRoute } from './layouts/error.route';
import { navbarRoute } from './layouts/navbar.route';
import { Authority } from 'app/shared/constants/authority.constants';

const LAYOUT_ROUTES = [navbarRoute, ...errorRoute];

@NgModule({
  imports: [
    RouterModule.forRoot(
      [
        {
          path: 'reports',
          data: {
            authorities: [Authority.USER],
          },
          loadChildren: () => import('./reports/reports-routing.module').then(m => m.ReportsRoutingModule),
        },
        {
          path: 'account',
          loadChildren: () =>
            import('./account/account.module').then(m => m.AccountModule),
        },
        // {
        //   path: 'old',
        //   loadChildren: () => import('./old/old.module').then(m => m.OldModule),
        // },
        ...LAYOUT_ROUTES,
      ],
      { enableTracing: false }
    ),
  ],
  exports: [RouterModule],
})
export class JhAppRoutingModule {}
