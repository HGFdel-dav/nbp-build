#import "MiniSightLog.h"
#include <stdatomic.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <errno.h>
#include <math.h>

static const NSUInteger MSDiagMaxBytes = 200 * 1024;
static atomic_bool MSDiagEnabled, MSDiagAvailable;
static atomic_ulong MSDiagConfigGeneration, MSDiagDetailGeneration;
static NSLock *MSDiagConfigLock;
static NSString *MSDiagContainer, *MSDiagRunID, *MSDiagProcess, *MSDiagFile;
static dispatch_queue_t MSDiagQueue;
static NSDateFormatter *MSDiagDate;
static NSSet *MSDiagFeatures, *MSDiagStages, *MSDiagResults, *MSDiagKeys;
static NSUInteger MSDiagPending;
static unsigned long long MSDiagSequence;

// Static ASCII identifiers only, not a general-purpose string logger.
static BOOL MSDiagIdentifier(id value) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSString *s = value;
    if (!s.length || s.length > 80) return NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-')) return NO;
    }
    NSString *lower = s.lowercaseString;
    return ![lower hasPrefix:@"sk-"] && ![lower hasPrefix:@"sk_"] &&
           ![lower hasPrefix:@"bearer"] && ![lower containsString:@"apikey"] &&
           ![lower containsString:@"api_key"] && ![lower containsString:@"token"];
}

static NSString *MSDiagRequest(id value) {
    if (![value isKindOfClass:NSString.class] || [value length] > 80) return nil;
    NSArray *parts = [value componentsSeparatedByString:@"/"];
    if (parts.count == 1) parts = [value componentsSeparatedByString:@"."];
    if (parts.count > 2) return nil;
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:parts.firstObject];
    if (!uuid) return nil;
    if (parts.count == 1) return uuid.UUIDString;
    NSString *generation = parts[1];
    if (!generation.length || generation.length > 15) return nil;
    for (NSUInteger i = 0; i < generation.length; i++)
        if ([generation characterAtIndex:i] < '0' || [generation characterAtIndex:i] > '9') return nil;
    return [NSString stringWithFormat:@"%@.%@", uuid.UUIDString, generation];
}

static BOOL MSDiagEnum(NSString *key, NSString *value) {
    static NSDictionary<NSString *, NSSet<NSString *> *> *allowed; static dispatch_once_t once;
    dispatch_once(&once, ^{ allowed = @{
        @"player_origin": [NSSet setWithArray:@[@"unknown", @"direct", @"pid", @"scoped"]],
        @"player_kind": [NSSet setWithArray:@[@"unknown", @"unsupported", @"netease", @"qq", @"kugou", @"kuwo", @"apple", @"luna", @"spotify"]],
        @"player_stage": [NSSet setWithArray:@[@"unknown", @"not_applicable", @"unavailable", @"selected", @"none"]],
        @"player_detail": [NSSet setWithArray:@[@"unknown", @"not_applicable", @"no_active_player", @"no_supported_player", @"media_controller_unavailable", @"player_bundle_missing", @"unsupported_player", @"player_pid_unresolved", @"player_pid_nonpositive", @"pid_api_unavailable", @"pid_controller_unavailable", @"pid_method_unavailable", @"pid_signature_missing", @"pid_signature_rejected", @"pid_mapping_missing", @"pid_resolution_exception", @"pid_changed_during_sample", @"netease_player_selected", @"supported_player_selected", @"netease_pid_selected", @"supported_pid_selected", @"scoped_player_selected", @"scoped_awaiting_callback", @"scoped_not_playing", @"scoped_ambiguous", @"scoped_identity_changed", @"scoped_sample_rejected"]],
        @"metadata_stage": [NSSet setWithArray:@[@"unknown", @"not_applicable", @"awaiting_fresh_info", @"coherent", @"missing"]],
        @"progress_stage": [NSSet setWithArray:@[@"unknown", @"not_applicable", @"available", @"missing"]],
        @"lyrics_stage": [NSSet setWithArray:@[@"unknown", @"inactive", @"media_api_unavailable", @"disabled", @"no_supported_player", @"awaiting_fresh_identity", @"metadata_missing", @"progress_missing", @"not_playing", @"fetching", @"awaiting_fetch", @"no_synced_lyrics", @"no_current_line", @"current_line"]],
        @"lyrics_route": [NSSet setWithArray:@[@"exact", @"search", @"qq_search", @"qq_lyric", @"positive_cache", @"negative_cache", @"cooldown"]],
        @"lyrics_detail": [NSSet setWithArray:@[@"unknown", @"not_applicable", @"lyrics_http", @"lyrics_cooldown", @"lyrics_network_error", @"lyrics_response_rejected", @"lyrics_not_found", @"lyrics_rate_limited", @"lyrics_service_unavailable", @"lyrics_timeout", @"lyrics_oversized", @"lyrics_track_mismatch", @"lyrics_instrumental", @"lyrics_invalid_lrc", @"lyrics_timeline", @"no_synced_lyrics", @"match_accepted", @"match_empty", @"match_title_rejected", @"match_artist_rejected", @"match_duration_rejected", @"match_invalid", @"match_ambiguous", @"match_mixed", @"match_no_timeline"]],
        @"reason_detail": [NSSet setWithArray:@[@"ok", @"busy", @"unavailable", @"cancelled", @"timeout", @"clients_error", @"permission_denied", @"no_origin", @"too_many_clients", @"path_error", @"no_clients", @"no_admitted_client", @"no_playing", @"multiple_playing", @"state_error", @"identity_changed", @"paused", @"stopped", @"interrupted", @"seeking", @"info_error", @"in_flight", @"inactive", @"disabled", @"fetching", @"awaiting_fetch", @"awaiting_fresh_identity", @"music_state", @"not_applicable", @"no_active_player", @"no_supported_player", @"media_controller_unavailable", @"player_bundle_missing", @"unsupported_player", @"player_pid_unresolved", @"player_pid_nonpositive", @"pid_api_unavailable", @"pid_controller_unavailable", @"pid_method_unavailable", @"pid_signature_missing", @"pid_signature_rejected", @"pid_mapping_missing", @"pid_resolution_exception", @"pid_changed_during_sample", @"netease_player_selected", @"supported_player_selected", @"netease_pid_selected", @"supported_pid_selected", @"scoped_player_selected", @"scoped_awaiting_callback", @"scoped_not_playing", @"scoped_ambiguous", @"scoped_identity_changed", @"scoped_sample_rejected", @"media_api_unavailable", @"metadata_missing", @"progress_missing", @"progress_invalid", @"not_playing", @"track_valid", @"lyrics_fetch", @"lyrics_timeline", @"lyrics_not_found", @"lyrics_http", @"lyrics_cooldown", @"lyrics_network_error", @"lyrics_response_rejected", @"lyrics_rate_limited", @"lyrics_service_unavailable", @"lyrics_timeout", @"lyrics_oversized", @"lyrics_track_mismatch", @"lyrics_instrumental", @"lyrics_invalid_lrc", @"no_synced_lyrics", @"no_current_line", @"lyrics_pending", @"lyrics_received", @"lyrics_no_space", @"current_line", @"awaiting_fresh_info", @"snapshot_verified", @"snapshot_write_failed", @"darwin_notification", @"container_changed", @"waiting_for_current_state", @"playing_without_lyrics_metadata", @"motion_only", @"device_locked", @"lock_state_unknown", @"not_visible_or_disabled", @"gate_closed", @"music_stale", @"blocked", @"hidden", @"unknown", @"daily_gate", @"daily_selected", @"action_decode_failed", @"daily_first_frame", @"music_input_mode", @"rhythm_frame_rejected", @"rhythm_owner_blocked", @"rhythm_transport_mode", @"rhythm_progress_evidence", @"rhythm_capture_health", @"website_outfit", @"presentation_invalidated", @"metadata_revalidate", @"metadata_lease_expired", @"identity_revalidate", @"identity_unavailable", @"player_changed", @"player_rejected", @"player_instance_changed", @"metadata_conflict", @"track_changed", @"confirmed_stop", @"candidate_expired", @"candidate_revalidated", @"playing_confirmed", @"confirmed_pause", @"phone_observe", @"phone_action", @"phone_confirm", @"phone_ocr", @"phone_stop"]],
        @"activity_mode": [NSSet setWithArray:@[@"lively", @"quiet", @"off"]],
        @"action": [NSSet setWithArray:@[@"none", @"interact", @"input", @"voice", @"menu", @"record", @"conversation"]],
        @"old": [NSSet setWithArray:@[@"none", @"interact", @"input", @"voice", @"menu", @"record", @"conversation", @"lively", @"quiet", @"off", @"natural", @"dark", @"light", @"above", @"below", @"system", @"send", @"return", @"0", @"1", @"2", @"3"]],
        @"new": [NSSet setWithArray:@[@"none", @"interact", @"input", @"voice", @"menu", @"record", @"conversation", @"lively", @"quiet", @"off", @"natural", @"dark", @"light", @"above", @"below", @"system", @"send", @"return", @"0", @"1", @"2", @"3"]],
        @"route": [NSSet setWithArray:@[@"idle", @"user", @"controller", @"approval", @"pet", @"bubble", @"chat", @"none", @"allow", @"deny", @"stopped", @"pet_off_or_not_pet_style", @"burst", @"reply"]],
        @"setting": [NSSet setWithArray:@[@"ai_adjust", @"ai_connection", @"ai_persona", @"minisight.actions.daily", @"minisight.activity", @"minisight.activity.interval", @"minisight.ai.adjust", @"minisight.ai.adjustments", @"minisight.ai.nickname", @"minisight.ai.permissions", @"minisight.ai.persona", @"minisight.ai.supplier", @"minisight.asset.source", @"minisight.bottomGap", @"minisight.chat.height", @"minisight.chat.theme", @"minisight.chat.tintAlpha", @"minisight.chat.tintHex", @"minisight.darkMode", @"minisight.diagnostics", @"minisight.dialogue.dwell", @"minisight.dialogue.return", @"minisight.dialogue.scale", @"minisight.dialogue.textScale", @"minisight.dragResponse", @"minisight.frameLimit", @"minisight.gesture.double", @"minisight.gesture.long", @"minisight.gesture.single", @"minisight.gravity", @"minisight.gravity.shake", @"minisight.gravity.strength", @"minisight.interaction", @"minisight.keyboard.avoid", @"minisight.longPress", @"minisight.mode", @"minisight.music.lyrics", @"minisight.music.motion", @"minisight.pet.costume", @"minisight.pet.tint", @"minisight.petSize", @"minisight.petSound", @"minisight.proactive", @"minisight.proactive.interval", @"minisight.quick.enabled", @"minisight.quick.lines", @"minisight.quick.order", @"minisight.quick.position", @"minisight.record", @"minisight.renderer", @"minisight.settings.revision", @"minisight.shown", @"minisight.style", @"minisight.voice.input", @"minisight.voice.reply", @"minisight.voice.snore", @"pet", @"shown"]],
        @"sensor": [NSSet setWithArray:@[@"none", @"device_motion", @"accelerometer"]],
        @"sensor_domain": [NSSet setWithArray:@[@"none", @"core_motion", @"other"]],
        @"source": [NSSet setWithArray:@[@"app", @"app_double_tap", @"app_local", @"bubble_tap", @"floating_bubbles", @"keyboard_dictation", @"menu_toggle", @"pet_second_tap", @"photos", @"plugin", @"plugin_double_tap", @"proactive", @"settings", @"user_drag"]],
        @"reason": [NSSet setWithArray:@[@"music_scoped_result", @"rhythm_waiting", @"rhythm_socket_error", @"rhythm_no_packets", @"rhythm_packet_rejected", @"rhythm_server_reset", @"rhythm_silent_frame", @"rhythm_frame_unqualified", @"rhythm_frame_qualified", @"rhythm_stream_stale", @"rhythm_send_error", @"rhythm_receive_error", @"rhythm_lease_sent", @"rhythm_lease_cancelled", @"rhythm_health_requested", @"rhythm_health_send_error", @"rhythm_health_timeout", @"rhythm_health_rejected", @"rhythm_service_bound", @"rhythm_frame_forwarded", @"rhythm_apply_invoked", @"rhythm_apply_blocked", @"allow", @"deny", @"sent", @"write_failed", @"oversized_command", @"plugin_no_reply", @"snapshot_verified", @"snapshot_write_failed", @"pet_unavailable", @"visible_ack", @"no_visible_ack", @"timeout", @"empty_transcript", @"recognizer_unavailable", @"cancelled", @"microphone_busy", @"voice_timeout", @"second_request", @"accelerometer_error", @"accelerometer", @"accelerometer_fallback", @"already_recording", @"already_sending", @"app_burst", @"app_listening", @"approval_visible", @"asset_verification", @"atlas_decoded", @"attachment_missing", @"capture_callback", @"capture_error", @"capture_requested", @"catalog_changed", @"chat_already_visible", @"clear_conversation", @"controller_state", @"current_generation", @"darwin_notification", @"destination", @"destroy", @"device_motion", @"device_motion_error", @"disabled", @"empty_input", @"encoding_incomplete", @"engine", @"file_publish", @"first_responder", @"first_sample", @"first_sample_timeout", @"first_video_frame", @"hard_deadline", @"hidden", @"host_configured", @"host_teardown", @"invalid_response", @"long_press", @"long_press_disabled", @"manual_disabled", @"missing_anchor", @"missing_host_scene", @"missing_or_invalid_atlas", @"model_request", @"no_app_reply", @"not_burst", @"not_recording", @"not_visible_or_sending", @"open_destination", @"permission", @"pet_hidden", @"pet_host_configured", @"pet_unavailable_capsule_fallback", @"plugin_burst", @"quarantined", @"request_app", @"revision_retry", @"revision_visible", @"runtime_snapshot", @"scene_background", @"scene_mismatch", @"sources_exhausted", @"stale_generation", @"stop_or_encoding", @"system", @"system_unavailable", @"teardown", @"timer", @"transport_rejected", @"transport_started", @"unknown", @"user", @"user_menu", @"verified_file", @"write_request", @"writer_failed", @"writer_init", @"wrong_renderer", @"no_supported_player", @"player_api_unavailable", @"media_controller_unavailable", @"no_active_player", @"player_bundle_missing", @"unsupported_player", @"netease_player_selected", @"supported_player_selected", @"progress_missing", @"progress_invalid", @"player_pid_unresolved", @"player_pid_nonpositive", @"pid_api_unavailable", @"pid_controller_unavailable", @"pid_method_unavailable", @"pid_signature_missing", @"pid_signature_rejected", @"pid_mapping_missing", @"pid_resolution_exception", @"pid_changed_during_sample", @"netease_pid_selected", @"supported_pid_selected", @"scoped_player_selected", @"scoped_awaiting_callback", @"scoped_not_playing", @"scoped_ambiguous", @"scoped_identity_changed", @"scoped_sample_rejected", @"metadata_missing", @"track_valid", @"lyrics_fetch", @"lyrics_timeline", @"no_synced_lyrics", @"lyrics_line", @"empty_line", @"floor_contact", @"landing_settle", @"landing_stand", @"landing_clear", @"feature_removed", @"legacy_request_rejected", @"blocked", @"lyrics_no_space", @"lyrics_received", @"no_current_line", @"current_line", @"not_playing", @"motion_only", @"lyrics_pending", @"media_api_unavailable", @"gate_closed", @"music_stale", @"device_locked", @"lock_state_unknown", @"lyrics_cooldown", @"lyrics_not_found", @"lyrics_rate_limited", @"lyrics_service_unavailable", @"lyrics_timeout", @"lyrics_oversized", @"lyrics_track_mismatch", @"lyrics_instrumental", @"lyrics_invalid_lrc", @"lyrics_network_error", @"lyrics_http", @"lyrics_response_rejected", @"music_state", @"pose_selected", @"pet_drag", @"released_with_velocity", @"released_static", @"not_visible_or_disabled", @"media_callback_timeout", @"waiting_for_current_state", @"playing_without_lyrics_metadata", @"gravity_shake", @"activity_applied", @"daily_gate", @"daily_selected", @"action_decode_failed", @"daily_first_frame", @"music_input_mode", @"rhythm_frame_rejected", @"rhythm_owner_blocked", @"rhythm_transport_mode", @"rhythm_progress_evidence", @"rhythm_capture_health", @"website_outfit", @"presentation_invalidated", @"metadata_revalidate", @"metadata_lease_expired", @"identity_revalidate", @"identity_unavailable", @"player_changed", @"player_rejected", @"player_instance_changed", @"metadata_conflict", @"track_changed", @"confirmed_stop", @"candidate_expired", @"candidate_revalidated", @"playing_confirmed", @"confirmed_pause", @"phone_observe", @"phone_action", @"phone_confirm", @"phone_ocr", @"phone_stop"]],
        @"renderer": [NSSet setWithArray:@[@"0", @"1", @"2"]], @"mode": [NSSet setWithArray:@[@"0", @"1", @"2"]],
        @"style": [NSSet setWithArray:@[@"0", @"1", @"2", @"3"]],
        @"field": [NSSet setWithArray:@[@"connection", @"endpoint"]],
        @"domain": [NSSet setWithArray:@[@"chat", @"runtime", @"settings", @"voice"]],
        @"issue": [NSSet setWithArray:@[@"0", @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9"]],
        @"finish": [NSSet setWithArray:@[@"content_filter", @"error", @"function_call", @"length", @"none", @"other", @"stop", @"tool_calls", @"unknown"]],
        @"version": [NSSet setWithArray:@[@"0.8.1", @"0.8.49", @"0.8.50", @"0.8.51", @"0.8.52", @"0.8.54", @"0.8.55", @"0.8.56"]]
    }; });
    return [allowed[key] containsObject:value];
}

static id MSDiagValue(NSString *key, id value) {
    if ([key isEqualToString:@"request"] && [value isKindOfClass:NSString.class]) return MSDiagRequest(value);
    if ([value isKindOfClass:NSNumber.class]) {
        double n = [value doubleValue];
        return isfinite(n) && fabs(n) <= 9007199254740991.0 ? value : nil;
    }
    if (!MSDiagIdentifier(value)) return nil;
    // revision may be a monotonic number or an app-generated UUID.
    if ([key isEqualToString:@"revision"]) return [[NSUUID alloc] initWithUUIDString:value] ? value : nil;
    return MSDiagEnum(key, value) ? value : nil;
    // Counters, flags and values not explicitly enumerated above are numeric.

}

static void MSDiagSetup(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        MSDiagConfigLock = [NSLock new];
        MSDiagQueue = dispatch_queue_create("com.openminis.minisight.diagnostic", DISPATCH_QUEUE_SERIAL);
        atomic_init(&MSDiagEnabled, false);
        atomic_init(&MSDiagAvailable, false);
        atomic_init(&MSDiagConfigGeneration, 0);
        atomic_init(&MSDiagDetailGeneration, 0);
        MSDiagRunID = NSUUID.UUID.UUIDString;
        NSString *process = NSProcessInfo.processInfo.processName;
        MSDiagProcess = MSDiagIdentifier(process) ? [process copy] : @"unknown";
        MSDiagFile = [process isEqualToString:@"SpringBoard"] ? @"diagnostic-plugin.log" : @"diagnostic-app.log";
        MSDiagDate = [NSDateFormatter new];
        MSDiagDate.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
        MSDiagDate.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        MSDiagDate.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
        MSDiagFeatures = [NSSet setWithArray:@[@"chat", @"settings", @"runtime", @"voice", @"ai", @"ai_test", @"assets", @"recording", @"gravity", @"drag", @"activity", @"screen", @"ownership", @"gesture", @"bubble", @"approval", @"music", @"lyrics", @"pet", @"name_wake"]];
        MSDiagStages = [NSSet setWithArray:@[@"save", @"receive", @"apply", @"show", @"layout", @"send", @"reply", @"display", @"close", @"skip", @"build", @"entry", @"editor", @"keyboard", @"composer", @"state", @"visibility", @"hide", @"begin", @"end", @"readback", @"publish", @"request", @"cancel", @"config", @"network", @"callback", @"parse", @"finish", @"ready", @"error", @"sample", @"stop", @"start", @"load", @"click", @"response", @"change", @"configure", @"deliver", @"readback", @"interruption", @"rotate", @"reload", @"identity", @"route", @"answer", @"single", @"double", @"long", @"install", @"picker", @"remove", @"local", @"source", @"daily_action", @"match", @"observe", @"execute"]];
        MSDiagResults = [NSSet setWithArray:@[@"ok", @"failed", @"skipped", @"cancelled", @"pending", @"unsupported", @"allow", @"deny", @"open", @"source"]];
        MSDiagKeys = [NSSet setWithArray:@[@"filter_bundle_missing", @"filter_pid_nonpositive", @"filter_bundle_unsupported", @"state", @"state_unknown", @"state_playing", @"state_paused", @"state_stopped", @"state_interrupted", @"state_seeking", @"error_domain", @"capture_clients", @"candidate_rejected", @"format_query_rejected", @"format_rejected", @"quantum_rejected", @"render_errors", @"invalid_buffers", @"ring_full", @"publish_failed", @"setting", @"source", @"sensor", @"sensor_domain", @"fallback", @"device_available", @"accelerometer_available", @"sensor_active", @"latency_ms", @"sample_age_ms", @"reason", @"request", @"revision", @"generation", @"issue", @"count", @"chars", @"duration_ms", @"renderer", @"visible", @"sending", @"keyboard", @"below", @"x", @"y", @"w", @"h", @"enabled", @"mode", @"style", @"field", @"code", @"domain", @"saved", @"readback", @"sequence", @"value", @"present", @"roll", @"samples", @"http", @"bytes", @"reasoning", @"finish", @"valid", @"executing", @"active", @"version", @"action", @"route", @"old", @"new", @"player_stage", @"player_detail", @"metadata_stage", @"progress_stage", @"lyrics_stage", @"lyrics_route", @"lyrics_detail", @"reason_detail", @"activity_mode", @"blockers", @"action_id", @"due_ms", @"frame_count", @"frame_index", @"input_mode", @"input_ready", @"player_origin", @"player_kind", @"read_stage", @"last_valid_age_ms", @"identity_epoch", @"match_total", @"match_title_rejected", @"match_artist_rejected", @"match_duration_rejected", @"match_invalid", @"match_ambiguous"]];
    });
}

void MSDiagConfigure(BOOL enabled, NSString *container) {
    MSDiagSetup();
    [MSDiagConfigLock lock];
    BOOL available = container.length > 0;
    BOOL active = enabled && available;
    if (![MSDiagContainer isEqualToString:container]) atomic_fetch_add(&MSDiagConfigGeneration, 1);
    if (atomic_load(&MSDiagEnabled) != active) atomic_fetch_add(&MSDiagDetailGeneration, 1);
    MSDiagContainer = [container copy];
    atomic_store(&MSDiagAvailable, available);
    atomic_store(&MSDiagEnabled, active);
    [MSDiagConfigLock unlock];
}

// The persistent sidecar lock survives rename, serializing rotation + append even
// for multiple same-role processes. Never lock the log inode that is rotated.
static void MSDiagAppend(NSData *data, NSString *container) {
    NSString *dir = [container stringByAppendingPathComponent:@"Documents/MiniSight"];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) return;
    NSString *path = [dir stringByAppendingPathComponent:MSDiagFile];
    NSString *old = [path stringByAppendingString:@".1"];
    // Legacy diagnostic.log / diagnostic.log.1 remain readable; never append to them.
    NSString *lockPath = [path stringByAppendingString:@".lock"];
    int lockFD = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lockFD < 0) return;
    fchmod(lockFD, 0600);
    if (flock(lockFD, LOCK_EX) != 0) { close(lockFD); return; }
    int fd = open(path.fileSystemRepresentation, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) { close(fd); fd = -1; }
        else {
            fchmod(fd, 0600);
            if ((unsigned long long)st.st_size + data.length > MSDiagMaxBytes) {
                close(fd); fd = -1;
                // POSIX rename replaces .1 atomically under the sidecar lock.
                if (rename(path.fileSystemRepresentation, old.fileSystemRepresentation) == 0)
                    fd = open(path.fileSystemRepresentation, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0600);
            }
        }
    }
    if (fd >= 0) {
        fchmod(fd, 0600);
        const uint8_t *bytes = data.bytes;
        NSUInteger offset = 0;
        while (offset < data.length) {
            ssize_t n = write(fd, bytes + offset, data.length - offset);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            offset += (NSUInteger)n;
        }
        close(fd);
    }
    flock(lockFD, LOCK_UN);
    close(lockFD);
}

static void MSDiagEnqueue(NSDictionary *event, BOOL detailed) {
    [MSDiagConfigLock lock];
    if (!atomic_load(&MSDiagAvailable) || (detailed && !atomic_load(&MSDiagEnabled)) || MSDiagPending >= 256) {
        [MSDiagConfigLock unlock]; return;
    }
    unsigned long epoch = atomic_load(&MSDiagConfigGeneration);
    unsigned long detailEpoch = atomic_load(&MSDiagDetailGeneration);
    NSString *container = [MSDiagContainer copy];
    unsigned long long seq = ++MSDiagSequence;
    NSDate *time = NSDate.date;
    ++MSDiagPending;
    // Submission under the lock preserves sequence order across producer threads.
    dispatch_async(MSDiagQueue, ^{
        @autoreleasepool {
            NSData *json = [NSJSONSerialization dataWithJSONObject:event options:0 error:nil];
            if (json.length && json.length <= 6144) {
                NSString *body = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
                NSString *line = [NSString stringWithFormat:@"%@ pid=%d process=%@ runId=%@ seq=%llu event=%@\n",
                    [MSDiagDate stringFromDate:time], getpid(), MSDiagProcess, MSDiagRunID, seq, body];
                NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
                // Container changes invalidate all queued events. Disabling
                // details invalidates only legacy records, never basic events.
                // No config lock across file I/O/flock: main-thread producers
                // only enqueue. One already-started append may finish during a
                // container/detail change; queued later records are invalidated.
                if (atomic_load(&MSDiagAvailable) && epoch == atomic_load(&MSDiagConfigGeneration) &&
                    (!detailed || (atomic_load(&MSDiagEnabled) && detailEpoch == atomic_load(&MSDiagDetailGeneration))))
                    MSDiagAppend(data, container);
            }
            [MSDiagConfigLock lock];
            --MSDiagPending;
            [MSDiagConfigLock unlock];
        }
    });
    [MSDiagConfigLock unlock];
}

void MSDiagEvent(NSString *feature, NSString *stage, NSString *result, NSDictionary<NSString *, id> *fields) {
    MSDiagSetup();
    if (!atomic_load(&MSDiagAvailable) || ![MSDiagFeatures containsObject:feature] ||
        ![MSDiagStages containsObject:stage] || ![MSDiagResults containsObject:result]) return;
    NSMutableDictionary *safe = [NSMutableDictionary dictionary];
    if ([fields isKindOfClass:NSDictionary.class]) {
        // Iterate the whitelist (bounded), never enumerate or describe unknown data.
        for (NSString *key in MSDiagKeys) {
            id value = MSDiagValue(key, fields[key]);
            if (value) safe[key] = [value copy];
        }
    }
    MSDiagEnqueue(@{@"v": @1, @"feature": [feature copy], @"stage": [stage copy],
                    @"result": [result copy], @"fields": safe}, NO);
}

void MSDiagMessage(NSString *message) {
    if (message.length) MSDiag(@"%@", message);
}

void MSDiag(NSString *format, ...) {
    MSDiagSetup();
    if (!atomic_load(&MSDiagEnabled) || !format.length) return;
    va_list args;
    va_start(args, format);
    NSString *body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (body.length > 2048) body = [body substringToIndex:2048];
    // ABI compatibility, without persisting free-form legacy messages. Extract
    // only known stages and typed counters/identifiers; no description/error text.
    static NSRegularExpression *head, *pairs;
    static NSSet *stages;
    static NSDictionary *aliases;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        head = [NSRegularExpression regularExpressionWithPattern:@"^(?:client=[A-Fa-f0-9-]{36} )?(chat|settings|runtime|voice|ai|recorder|gravity|activity|screen|front|plugin)\\b(?: ([A-Za-z_-]+))?" options:0 error:nil];
        pairs = [NSRegularExpression regularExpressionWithPattern:@"(?:^| )([A-Za-z_]+)=([A-Za-z0-9_./-]+)(?= |$)" options:0 error:nil];
        stages = [NSSet setWithArray:@[@"save", @"receive", @"apply", @"show", @"layout", @"send", @"send-entry", @"reply", @"display", @"close", @"skip", @"cancel", @"handle", @"begin", @"deadline", @"config", @"network", @"callback", @"parse", @"finish", @"state", @"result", @"container", @"request", @"opening"]];
        aliases = @{@"ui_generation": @"generation", @"rows": @"count", @"text_len": @"chars", @"contentlen": @"chars", @"errorCode": @"code", @"status": @"code", @"http": @"code"};
    });
    NSTextCheckingResult *match = [head firstMatchInString:body options:0 range:NSMakeRange(0, body.length)];
    if (!match) return;
    NSString *feature = [body substringWithRange:[match rangeAtIndex:1]];
    NSString *stage = @"status";
    if ([match rangeAtIndex:2].location != NSNotFound) {
        NSString *candidate = [body substringWithRange:[match rangeAtIndex:2]];
        if ([stages containsObject:candidate]) stage = candidate;
    }
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    NSString *result = @"pending";
    for (NSTextCheckingResult *pair in [pairs matchesInString:body options:0 range:NSMakeRange(0, body.length)]) {
        NSString *key = [body substringWithRange:[pair rangeAtIndex:1]];
        NSString *raw = [body substringWithRange:[pair rangeAtIndex:2]];
        if (([key isEqualToString:@"success"] && [raw isEqualToString:@"0"]) ||
            ([key isEqualToString:@"kind"] && [raw isEqualToString:@"error"])) result = @"failed";
        else if ([key isEqualToString:@"kind"] && [raw isEqualToString:@"cancelled"]) result = @"cancelled";
        else if (([key isEqualToString:@"success"] && [raw isEqualToString:@"1"]) ||
                 ([stage isEqualToString:@"display"] && [key isEqualToString:@"kind"] && [raw isEqualToString:@"answer"])) result = @"ok";
        key = aliases[key] ?: key;
        if (![MSDiagKeys containsObject:key]) continue;
        NSScanner *scanner = [NSScanner scannerWithString:raw];
        double number;
        id value = [scanner scanDouble:&number] && scanner.isAtEnd ? @(number) : raw;
        value = MSDiagValue(key, value);
        if (value) fields[key] = value;
    }
    if ([stage isEqualToString:@"cancel"]) result = @"cancelled";
    if ([feature isEqualToString:@"ai"] && [stage isEqualToString:@"finish"] &&
        [fields[@"issue"] isKindOfClass:NSNumber.class])
        result = [fields[@"issue"] integerValue] == 0 ? @"ok" : @"failed";
    MSDiagEnqueue(@{@"v": @1, @"legacy": @YES, @"feature": feature,
                    @"stage": stage, @"result": result, @"fields": fields}, YES);
}


void MSDiagSettingsSnapshot(NSString *stage, NSString *source, NSDictionary<NSString *, id> *preferences) {
    if (![preferences isKindOfClass:NSDictionary.class]) return;
    MSDiagSetup();
    if (!atomic_load(&MSDiagAvailable) || ![MSDiagStages containsObject:stage]) return;
    NSString *safeSource = MSDiagValue(@"source", source);
    if (!safeSource) return;
    // Cache only the bounded, sanitized fields below. Private readback metadata
    // may change each refresh; it must not evict useful action/lyrics evidence.
    static NSMutableDictionary<NSString *, NSDictionary *> *lastFields;
    static unsigned long lastEpoch;
    id revision = MSDiagValue(@"revision", preferences[@"minisight.settings.revision"]);
    for (NSString *key in @[@"minisight.renderer", @"minisight.style", @"minisight.mode",
        @"minisight.petSize", @"minisight.actions.daily", @"minisight.keyboard.avoid", @"minisight.activity",
        @"minisight.activity.interval", @"minisight.frameLimit", @"minisight.shown",
        @"minisight.music.lyrics", @"minisight.music.motion", @"minisight.gravity",
        @"minisight.record", @"minisight.longPress", @"minisight.diagnostics",
        @"minisight.chat.height", @"minisight.chat.theme", @"minisight.chat.tintHex", @"minisight.chat.tintAlpha"]) {
        id raw = preferences[key];
        NSMutableDictionary *fields = [@{@"setting": key, @"source": safeSource,
            @"present": @(raw != nil)} mutableCopy];
        if (revision) fields[@"revision"] = revision;
        if ([raw isKindOfClass:NSNumber.class]) fields[@"value"] = MSDiagValue(@"value", raw);
        else if ([key isEqualToString:@"minisight.activity"]) {
            id mode = MSDiagValue(@"activity_mode", raw);
            if (mode) fields[@"activity_mode"] = mode;
        } else if ([key isEqualToString:@"minisight.chat.tintHex"] &&
                 [raw isKindOfClass:NSString.class] && [raw length] == 6) {
            NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"] invertedSet];
            if ([raw rangeOfCharacterFromSet:invalid].location == NSNotFound) {
                unsigned int rgb = 0;
                if ([[NSScanner scannerWithString:raw] scanHexInt:&rgb]) fields[@"value"] = @(rgb);
            }
        }
        NSString *identity = [NSString stringWithFormat:@"%@/%@/%@", safeSource, stage, key];
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        BOOL emit = YES;
        [MSDiagConfigLock lock];
        unsigned long epoch = atomic_load(&MSDiagConfigGeneration);
        if (!lastFields || epoch != lastEpoch) { lastFields = [NSMutableDictionary dictionary]; lastEpoch = epoch; }
        NSDictionary *previous = lastFields[identity];
        if (previous && [previous[@"fields"] isEqual:fields] && now - [previous[@"time"] doubleValue] < 60.) emit = NO;
        if (emit) {
            if (lastFields.count >= 128 && !previous) [lastFields removeAllObjects];
            lastFields[identity] = @{@"fields": [fields copy], @"time": @(now)};
        }
        [MSDiagConfigLock unlock];
        if (emit) MSDiagEvent(@"settings", stage, @"pending", fields);
    }
}
