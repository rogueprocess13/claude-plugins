import { NgModule } from '@angular/core';
import { RouterModule } from '@angular/router';

@NgModule({ imports: [RouterModule.forChild([{ path: 'eager-page', component: EagerComponent }])] })
export class EagerModule {}
