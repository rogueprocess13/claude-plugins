import { NgModule } from '@angular/core';
import { RouterModule, Routes } from '@angular/router';

const routes: Routes = [
  { path: 'audits', component: AuditsComponent, data: { authorities: ['ROLE_AUDITOR'] } },
];

@NgModule({ imports: [RouterModule.forChild(routes)], exports: [RouterModule] })
export class LegacyRoutingModule {}
