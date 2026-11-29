#import "MSPetSongResolver.h"
static void test(void) __attribute__((unused));
static void test(void) {
 NSData *d=[@"{\"code\":200,\"result\":{\"songs\":[{\"id\":347230,\"name\":\"海阔天空\",\"artists\":[{\"name\":\"Beyond\"}],\"album\":{\"name\":\"乐与怒\"},\"duration\":326000}]}}" dataUsingEncoding:NSUTF8StringEncoding];
 NSCAssert(MSPSParseCandidates(d,NO).count==1,@"parse candidate");
 NSCAssert(!MSPSParseCandidates([@"[]" dataUsingEncoding:NSUTF8StringEncoding],NO).count,@"reject wrong root");
 NSCAssert(!MSPSParseCandidates([@"{\"code\":200,\"songs\":[null,{},42]}" dataUsingEncoding:NSUTF8StringEncoding],YES).count,@"bad rows");
 NSCAssert(MSPSNumber(@YES)!=MSPSNumber(@YES),@"boolean is not duration");
 NSMutableDictionary *root=[[NSJSONSerialization JSONObjectWithData:d options:NSJSONReadingMutableContainers error:NULL] mutableCopy];
 NSMutableDictionary *row=root[@"result"][@"songs"][0];row[@"id"]=@YES;
 NSData *bad=[NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
 NSCAssert(!MSPSParseCandidates(bad,NO).count,@"boolean is not a song id");
 NSDictionary *q=@{@"code":@0,@"data":@{@"song":@{@"list":@[@{@"type":@0,@"songid":@97773,@"songmid":@"0039MnYb0qxYhV",@"songname":@"晴天",@"albumname":@"叶惠美",@"singer":@[@{@"name":@"周杰伦"}],@"interval":@269}]}}};
 NSData *qd=[NSJSONSerialization dataWithJSONObject:q options:0 error:NULL];
 NSArray *qq=MSPQQParseCandidates(qd,MSPQQSearchResponse);
 NSCAssert(qq.count==1 && [qq[0][@"songmid"] isEqual:@"0039MnYb0qxYhV"] && [qq[0][@"duration"] doubleValue]==269,@"QQ id/mid/seconds");
 NSMutableDictionary *qroot=[[NSJSONSerialization JSONObjectWithData:qd options:NSJSONReadingMutableContainers error:NULL] mutableCopy];
 NSMutableDictionary *qr=qroot[@"data"][@"song"][@"list"][0];qr[@"songid"]=@YES;
 NSCAssert(!MSPQQParseCandidates([NSJSONSerialization dataWithJSONObject:qroot options:0 error:NULL],MSPQQSearchResponse).count,@"QQ boolean id rejected");
 char url[2048];NSCAssert(MSPQQBuildSongURL(MSPQQSongMID,"0039MnYb0qxYhV",0,url,sizeof(url)),@"QQ URL");
 NSCAssert(!MSPQQBuildSongURL(MSPQQSongMID,"97773",0,url,sizeof(url)),@"ID is not MID");
 // Compile only: never call start/openURL, resolve installed apps or read MR.
}
int main(void) {@autoreleasepool{test();}return 0;}
