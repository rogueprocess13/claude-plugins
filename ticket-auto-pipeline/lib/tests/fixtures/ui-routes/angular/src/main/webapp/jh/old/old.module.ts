import { NgModule } from '@angular/core';
import { RouterModule } from '@angular/router';
import { oldRoute } from './old.route';

@NgModule({ imports: [RouterModule.forChild(oldRoute)] })
export class OldModule {}
