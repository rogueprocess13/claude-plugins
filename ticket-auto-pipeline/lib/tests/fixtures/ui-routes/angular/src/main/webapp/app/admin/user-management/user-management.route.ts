import { inject } from '@angular/core';
import { ActivatedRouteSnapshot, Routes } from '@angular/router';

import UserManagementComponent from './list/user-management.component';
import UserManagementDetailComponent from './detail/user-management-detail.component';
import UserManagementUpdateComponent from './update/user-management-update.component';

const userManagementRoute: Routes = [
  {
    path: '',
    component: UserManagementComponent,
    data: {
      defaultSort: 'id,asc',
    },
  },
  {
    path: ':login/view',
    component: UserManagementDetailComponent,
    resolve: {
      user: (route: ActivatedRouteSnapshot) => (route.params['login'] ? inject(Svc).find(route.params['login']) : of(null)),
    },
  },
  {
    path: ':login/edit',
    component: UserManagementUpdateComponent,
    data: { authorities: ['ROLE_ADMIN', 'ROLE_USER_EDITOR'] },
  },
];

export default userManagementRoute;
