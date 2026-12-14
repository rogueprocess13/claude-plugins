import { NgModule } from '@angular/core';
import { JhAppRoutingModule } from './app-routing.module';
import { EagerModule } from './eager/eager.module';

@NgModule({ imports: [JhAppRoutingModule, EagerModule] })
export class JhAppModule {}
