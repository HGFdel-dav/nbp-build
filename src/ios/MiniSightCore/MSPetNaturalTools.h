- (NSArray *)operationToolSchemas {
    NSMutableArray *schemas=[NSMutableArray arrayWithObject:[MiniSightAI launchToolSchema]];
    [schemas addObject:@{@"type":@"function",@"function":@{@"name":@"request_phone_session",@"description":@"当用户要求在手机上完成跨应用或多步骤操作（如刷视频、在某应用里搜索/点击/滑动/填写、给指定人发消息、查看当前屏幕内容并处理、更改设置等），且仅靠单次打开应用或点歌无法完成时调用。闲聊、知识问答、引用、否定、假设时不要调用。",@"parameters":@{@"type":@"object",@"properties":@{@"goal":@{@"type":@"string",@"description":@"用户本次要完成的完整目标"}},@"required":@[@"goal"],@"additionalProperties":@NO}}}];
    if (!self.toolOperation) return schemas;
    [schemas addObject:@{@"type":@"function",@"function":@{@"name":@"play_music",@"description":@"用户明确要在音乐应用播放一首歌时使用。复用真实曲库检索和播放回执；不能把打开应用当播放成功。没有指定歌曲时先问用户，不猜歌。",@"parameters":@{@"type":@"object",@"additionalProperties":@NO,@"properties":@{@"source":@{@"type":@"string",@"enum":@[@"网易云音乐",@"QQ音乐"]},@"query":@{@"type":@"string",@"description":@"用户要求的歌曲和歌手，不含命令前缀"}},@"required":@[@"source",@"query"]}}}];
    [schemas addObject:@{@"type":@"function",@"function":@{@"name":@"choose_music",@"description":@"用户选择上一轮查到的歌曲候选时使用，例如第二首；index从1开始。必须是当前候选，不猜曲库ID。",@"parameters":@{@"type":@"object",@"additionalProperties":@NO,@"properties":@{@"index":@{@"type":@"integer",@"minimum":@1,@"maximum":@5}},@"required":@[@"index"]}}}];
    return schemas;
}

- (BOOL)handleMusicTool:(NSString *)name arguments:(NSDictionary *)args
                  call:(NSDictionary *)call message:(NSDictionary *)message
             container:(NSString *)container generation:(unsigned long)generation {
    if (![name isEqualToString:@"play_music"] && ![name isEqualToString:@"choose_music"]) return NO;
    BOOL valid=self.toolOperation && self.toolRequest && self.toolMessages;
    if ([name isEqualToString:@"play_music"]) {
        id source=args[@"source"], query=args[@"query"];
        valid=valid && args.count==2 && [source isKindOfClass:NSString.class] &&
            [@[@"网易云音乐",@"QQ音乐"] containsObject:source] &&
            [query isKindOfClass:NSString.class] && [query length]>0 && [query length]<=160 &&
            [query rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location==NSNotFound;
    } else {
        id index=args[@"index"];
        valid=valid && args.count==1 && [index isKindOfClass:NSNumber.class] &&
            CFGetTypeID((__bridge CFTypeRef)index)!=CFBooleanGetTypeID() &&
            isfinite([index doubleValue]) && [index doubleValue]==[index integerValue] &&
            [index integerValue]>=1 && [index integerValue]<=5;
    }
    if (!valid) {
        [self finishIssue:MiniSightAIIssueNone status:200 text:@"音乐操作参数不完整，尚未执行。" retryAfterSeconds:0 generation:generation];
        return YES;
    }
    BOOL current=MSChatAcceptsReply(&_requestState,generation) && self.toolsEnabled &&
        [container isEqualToString:self.containerPath ?: @""];
    if (!MSExecMayDispatch(&_executionPolicy,generation,current,YES,1)) {
        [self finishIssue:MiniSightAIIssueEmpty status:200 text:@"本次请求已取消或已执行过，未再次操作。" retryAfterSeconds:0 generation:generation];
        return YES;
    }
    NSDictionary *safeCall=@{@"id":call[@"id"],@"type":@"function",@"function":@{@"name":name,@"arguments":call[@"function"][@"arguments"]}};
    [self.toolMessages addObject:@{@"role":@"assistant",@"content":NSNull.null,@"tool_calls":@[safeCall]}];
    __weak typeof(self) weakSelf=self;
    __block BOOL settled=NO;
    NSString *callID=call[@"id"];
    self.toolOperation(name,args,^(NSDictionary *result) {
        NSCAssert([NSThread isMainThread],@"music tool receipt must be main-thread");
        typeof(self) owner=weakSelf;
        if (settled || !owner || !MSChatAcceptsReply(&owner->_requestState,generation)) return;
        settled=YES;
        owner.toolOperationCancel=nil;
        NSData *data=[NSJSONSerialization dataWithJSONObject:result ?: @{} options:0 error:nil];
        if (!data || data.length>8192) {
            [owner finishIssue:MiniSightAIIssueNone status:200 text:@"未取得有效音乐执行回执，不能确认播放。" retryAfterSeconds:0 generation:generation];
            return;
        }
        NSString *payload=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        NSString *note=[result[@"notice"] isKindOfClass:NSString.class] ? result[@"notice"] : @"音乐操作已返回，播放结果以回执为准。";
        owner.toolReceipt=note;
        MSChatContextAdd(&owner->_history, MSChatRoleAssistant, note.UTF8String);
        [owner.toolMessages addObject:@{@"role":@"tool",@"tool_call_id":callID,@"content":payload}];
        MSDiagEvent(@"command",@"tool_result",@"ok",@{@"code":result[@"code"] ?: @0,@"request":[NSString stringWithFormat:@"%@/%lu",owner.diagnosticClientID,generation]});
        [owner continueToolsInContainer:container generation:generation];
    });
    return YES;
}
