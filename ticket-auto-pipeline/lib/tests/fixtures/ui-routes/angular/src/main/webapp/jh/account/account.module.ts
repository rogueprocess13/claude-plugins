import { NgModule } from '@angular/core';
import { RouterModule } from '@angular/router';
import { accountState } from './account.route';

@NgModule({ imports: [RouterModule.forChild(accountState)] })
export class AccountModule {}
