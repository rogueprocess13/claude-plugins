import { NgModule } from '@angular/core';
import { RouterModule } from '@angular/router';
import { ledgerRoute } from './ledger.route';

@NgModule({ imports: [RouterModule.forChild(ledgerRoute)] })
export class LedgerModule {}
