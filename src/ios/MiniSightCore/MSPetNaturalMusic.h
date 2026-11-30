// Included inside MiniSightChatPanel implementation. Existing SongAction owns
// resolution, candidate selection, exact-source launch and playback receipt.
- (void)naturalMusicOperation:(NSString *)name arguments:(NSDictionary *)args
                      reply:(void (^)(NSDictionary *))reply {
    if (!self.visible || !self.ai || !self.containerPath.length) {
        reply(@{@"status":@"failed",@"notice":@"当前聊天已关闭，没有执行音乐操作。"}); return;
    }
    BOOL choose=[name isEqualToString:@"choose_music"];
    MSPetSongAction *action=self.songAction;
    if (choose && (!action || !action.choosing || action.finalized)) {
        reply(@{@"status":@"failed",@"notice":@"没有仍有效的歌曲候选，请重新指定歌曲。"}); return;
    }
    if (!choose) {
        if (action && !action.finalized && !action.choosing) {
            reply(@{@"status":@"failed",@"notice":@"上一项音乐操作尚未结束，没有重复启动。"}); return;
        }
        if (action && !action.finalized) [action cancel:NO];
        action=[MSPetSongAction new]; action.containerPath=self.containerPath;
        self.songAction=action;
    }
    unsigned long ownerGeneration=self.requestGeneration;
    __weak MiniSightChatPanel *weakSelf=self;
    __weak MSPetSongAction *weakAction=action;
    __block BOOL delivered=NO;
    self.ai.toolOperationCancel=^{
        MiniSightChatPanel *panel=weakSelf; MSPetSongAction *work=weakAction;
        if (panel.songAction==work && !work.finalized && !work.awaitingReceipt) {
            [work cancel:NO]; panel.songAction=nil;
        }
    };
    action.update=^(NSString *notice, BOOL busy, BOOL terminal) {
        MiniSightChatPanel *panel=weakSelf; MSPetSongAction *work=weakAction;
        if (!panel || !work || panel.songAction!=work) return;
        if (terminal) panel.songAction=nil;
        if (terminal && panel.detachedSongReceipt==work) {
            panel.detachedSongReceipt=nil;
            if (notice.length) {
                if (panel.visible) [panel appendNotice:notice];
                else panel.pendingSongNotice=notice;
            }
            return; // Host deactivation cancelled the AI turn, not the player's receipt.
        }
        if (ownerGeneration!=panel.requestGeneration || delivered) return;
        if (busy && !terminal) return;
        delivered=YES;
        NSString *status=terminal ? (work.lastResultCode==7502 ? @"verified" :
            work.lastResultCode==7501 ? @"metadata_matched" : @"unverified") : @"choice_required";
        NSMutableDictionary *result=[@{@"status":status,@"code":@(work.lastResultCode),
            @"notice":notice ?: @"音乐操作已返回，但没有播放成功证明。"} mutableCopy];
        if (!terminal && work.choosing) {
            NSMutableArray *choices=[NSMutableArray array]; NSUInteger i=0;
            NSMutableString *noticeText=[NSMutableString stringWithString:@"找到多个音乐版本，请说明你想播放哪一个："];
            for (NSDictionary *item in work.candidates) {
                if (i>=5) break;
                NSString *title=[item[@"title"] isKindOfClass:NSString.class] ? item[@"title"] : @"";
                NSString *artist=[item[@"artist"] isKindOfClass:NSString.class] ? item[@"artist"] : @"";
                NSString *label=[NSString stringWithFormat:@"%@ — %@",title,artist];
                if (label.length>256) label=[label substringToIndex:256];
                [choices addObject:@{@"index":@(++i),@"label":label}];
                [noticeText appendFormat:@"\n%lu. %@",(unsigned long)i,label];
            }
            result[@"notice"]=noticeText;
            result[@"candidates"]=choices;
        }
        reply(result);
    };
    if (choose) [action choose:[args[@"index"] integerValue]];
    else {
        [action start:@{@"app":args[@"source"],@"song":args[@"query"]}];
    }
}
