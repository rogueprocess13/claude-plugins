import { NgModule } from '@angular/core';
import { RouterModule } from '@angular/router';
import { auditsRoute } from './audits.route';

@NgModule({ imports: [RouterModule.forChild([auditsRoute])] })
export class AuditsModule {}
