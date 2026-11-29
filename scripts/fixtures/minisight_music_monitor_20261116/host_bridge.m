// Appended to verbatim production helpers. No playback/device/network.
int main(void) { @autoreleasepool {
 double now=NSDate.date.timeIntervalSince1970;
 NSMutableDictionary *s=[@{@"progressAvailable":@YES,@"motionRate":@1,@"motionTime":@888,
 @"time":@(now),@"progressPosition":@20.25,@"progressSampleTime":@(now-.5),@"rhythmGeneration":@7,@"generation":@99} mutableCopy];
 MiniSightProgressSample measured=MiniSightSnapshotMeasuredSample(s);
 assert(measured.position==20.25 && measured.rate==1 && measured.sampleWall==now-.5);
 assert(MiniSightSnapshotMusicToken(s)==7);
 for(id bad in @[@NO,@1,@0,@"true",NSNull.null]) {
  s[@"progressAvailable"]=bad; assert(isnan(MiniSightSnapshotMeasuredSample(s).position));
 }
 [s removeObjectForKey:@"progressAvailable"]; assert(isnan(MiniSightSnapshotMeasuredSample(s).position));
 s[@"progressAvailable"]=@YES;
 for(NSString *key in @[@"motionRate",@"progressPosition",@"progressSampleTime"]) {
  id saved=s[key];
  for(id bad in @[@YES,@"1",@(NAN),@(INFINITY),NSNull.null]) {
   s[key]=bad; assert(isnan(MiniSightSnapshotMeasuredSample(s).position));
  }
  [s removeObjectForKey:key]; assert(isnan(MiniSightSnapshotMeasuredSample(s).position)); s[key]=saved;
 }
 s[@"progressSampleTime"]=@(now-6.1); assert(isnan(MiniSightSnapshotMeasuredSample(s).position));
 s[@"progressSampleTime"]=@(now+2); assert(isnan(MiniSightSnapshotMeasuredSample(s).position));
 s[@"progressSampleTime"]=@0; assert(isnan(MiniSightSnapshotMeasuredSample(s).position));
 s[@"progressSampleTime"]=@(now-.1); s[@"motionRate"]=@2;
 assert(MiniSightSnapshotMeasuredSample(s).rate==2 && MiniSightSnapshotMusicToken(s)==7);
 for(NSNumber *bad in @[@0,@(-1),@4.01]) { s[@"motionRate"]=bad;assert(isnan(MiniSightSnapshotMeasuredSample(s).position)); }
 s[@"motionRate"]=@1;
 for(NSNumber *bad in @[@(-1),@3601]) { s[@"progressPosition"]=bad;assert(isnan(MiniSightSnapshotMeasuredSample(s).position)); }
 s[@"progressPosition"]=@3599.9; s[@"progressSampleTime"]=@(now-1);
 assert(MiniSightSnapshotMeasuredSample(s).position==3599.9); // no interpolation
 for(id bad in @[@YES,@0,@(-1),@1.5,@(NAN),@(INFINITY),@9007199254740992.0,@"7",NSNull.null]) {
  s[@"rhythmGeneration"]=bad;assert(MiniSightSnapshotMusicToken(s)==0);
 }
 [s removeObjectForKey:@"rhythmGeneration"]; assert(MiniSightSnapshotMusicToken(s)==99);
 s[@"generation"]=@YES; assert(MiniSightSnapshotMusicToken(s)==0);
 [s removeObjectForKey:@"generation"]; assert(MiniSightSnapshotMusicToken(s)==0);
 puts("NATIVE PASS: immutable three-field sample and independent music token");return 0;
} }
