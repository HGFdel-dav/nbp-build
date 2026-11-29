#import "MSPetSongIntent.h"
static void test(void) __attribute__((unused));
static void test(void) {
 NSDictionary *i=MSPetSongIntent(@"帮我打开QQ音乐，并播放一首《光辉岁月》");
 NSCAssert([i[@"app"] isEqual:@"QQ音乐"] && [i[@"song"] isEqual:@"光辉岁月"], @"compound request");
 NSCAssert(!MSPetSongIntent(@"你知道怎么打开QQ音乐并播放歌曲吗"), @"chat not command");
 NSCAssert(!MSPetSongIntent(@"打开地图"), @"simple open preserved");
 NSCAssert(!MSPetSongIntent(@"打开并播放"), @"empty rejected");
}
int main(void) {
 @autoreleasepool { test(); }
 return 0;
}
