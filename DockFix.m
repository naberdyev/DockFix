#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <os/log.h>

// Dock delivers AppKit tracking types through its process-specific Quartz tap.
static const CGEventType MouseExit = (CGEventType)NSEventTypeMouseExited;
static const CGEventType MouseEnter = (CGEventType)NSEventTypeMouseEntered;
static const int64_t ReplayTag = 0x446f636b466978;
static pid_t dockPID;
static CFMachPortRef tap;
static CFRunLoopSourceRef tapSource;
static dispatch_source_t processWatch;
static CGEventRef savedExit, savedEnter;
static NSTimeInterval exitAt, enterAt, physicalDepartureAt;
static id departureMonitor;
static NSUInteger monitorTicket;
static NSUserDefaults *settings;
static dispatch_queue_t inspectionQueue;
static NSUInteger generation;
static NSUInteger attachment;
static BOOL waitingForDeparture;
static NSTimeInterval lastSwitch;
typedef struct {
    CGRect frame;
    BOOL menu;
} DockSnapshot;
typedef void (^SnapshotHandler)(DockSnapshot);
static SnapshotHandler pending;
static BOOL inspecting;

static NSTimeInterval Now(void) {
    return NSProcessInfo.processInfo.systemUptime;
}

static pid_t CurrentDock(void) {
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.dock"].firstObject.processIdentifier;
}

static void ClearExit(void) {
    if (savedExit) CFRelease(savedExit);
    savedExit = NULL;
    exitAt = 0;
}

static void StopWatchingDeparture(void) {
    monitorTicket++;
    if (departureMonitor) [NSEvent removeMonitor:departureMonitor];
    departureMonitor = nil;
    waitingForDeparture = NO;
}

static void CancelChecks(void) {
    generation++;
    pending = nil;
    StopWatchingDeparture();
}

static void ResetTracking(void) {
    CancelChecks();
    lastSwitch = 0;
    ClearExit();
    if (savedEnter) CFRelease(savedEnter);
    savedEnter = NULL;
    enterAt = physicalDepartureAt = 0;
}

static BOOL ButtonDown(void) {
    for (CGMouseButton button = kCGMouseButtonLeft; button <= kCGMouseButtonCenter; button++) {
        if (CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, button)) return YES;
    }
    return NO;
}

static id Read(AXUIElementRef element, CFStringRef key) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element, key, &value) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(value);
}

static DockSnapshot Inspect(pid_t pid) {
    DockSnapshot result = {CGRectNull, NO};
    AXUIElementRef dock = AXUIElementCreateApplication(pid);
    if (!dock) return result;
    AXUIElementSetMessagingTimeout(dock, 0.10);
    id children = Read(dock, kAXChildrenAttribute);
    CFRelease(dock);
    if (![children isKindOfClass:NSArray.class]) return result;
    for (id child in children) {
        if (CFGetTypeID((__bridge CFTypeRef)child) != AXUIElementGetTypeID()) continue;
        AXUIElementRef element = (__bridge AXUIElementRef)child;
        AXUIElementSetMessagingTimeout(element, 0.10);
        id role = Read(element, kAXRoleAttribute);
        if ([role isEqual:@"AXMenu"]) return (DockSnapshot){CGRectNull, YES};
        if (![role isEqual:@"AXList"]) continue;
        id value = Read(element, CFSTR("AXFrame"));
        CGRect frame;
        if (value && CFGetTypeID((__bridge CFTypeRef)value) == AXValueGetTypeID() &&
            AXValueGetValue((__bridge AXValueRef)value, kAXValueCGRectType, &frame) &&
            isfinite(frame.origin.x) && isfinite(frame.origin.y) &&
            isfinite(frame.size.width) && isfinite(frame.size.height) &&
            frame.size.width > 0 && frame.size.height > 0) result.frame = frame;
    }
    return result;
}

static BOOL OnScreen(CGRect frame, CGRect bounds, NSString *edge) {
    CGRect overlap = CGRectIntersection(frame, bounds);
    if (CGRectIsNull(overlap) || overlap.size.width <= 2 || overlap.size.height <= 2) return NO;
    if ([edge isEqual:@"left"]) return fabs(CGRectGetMinX(frame) - CGRectGetMinX(bounds)) <= 48;
    if ([edge isEqual:@"right"]) return fabs(CGRectGetMaxX(frame) - CGRectGetMaxX(bounds)) <= 48;
    return fabs(CGRectGetMaxY(frame) - CGRectGetMaxY(bounds)) <= 48;
}

static BOOL Visible(CGRect frame) {
    NSString *edge = [settings stringForKey:@"orientation"];
    for (NSScreen *screen in NSScreen.screens) {
        NSNumber *number = screen.deviceDescription[@"NSScreenNumber"];
        if (number && OnScreen(frame, CGDisplayBounds(number.unsignedIntValue), edge)) return YES;
    }
    return NO;
}

// All mutable state belongs to the main queue. Keep at most one pending AX
// request, so an old hover can't build a backlog ahead of the next swipe.
static void RunInspection(void) {
    if (inspecting || !pending) return;
    inspecting = YES;
    SnapshotHandler handler = pending;
    pending = nil;
    NSUInteger ticket = generation;
    pid_t pid = dockPID;
    dispatch_async(inspectionQueue, ^{
        @autoreleasepool {
            DockSnapshot snapshot = Inspect(pid);
            dispatch_async(dispatch_get_main_queue(), ^{
                inspecting = NO;
                if (ticket == generation && pid == dockPID) handler(snapshot);
                RunInspection();
            });
        }
    });
}

static void RefreshConnection(NSUInteger retry);
static void CheckAfterSwitch(NSTimeInterval changedAt, NSUInteger attempt, NSUInteger retry);

static void WatchDeparture(CGRect frame, BOOL afterSwitch) {
    StopWatchingDeparture();
    waitingForDeparture = afterSwitch;
    NSUInteger ticket = monitorTicket;
    CGRect region = CGRectInset(frame, -16, -16);
    departureMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskMouseMoved
        handler:^(NSEvent *event) {
            if (ticket != monitorTicket) return;
            CGEventRef sample = event.CGEvent;
            if (!sample || CGRectContainsPoint(region, CGEventGetLocation(sample))) return;
            BOOL recover = waitingForDeparture;
            StopWatchingDeparture();
            physicalDepartureAt = Now();
            if (recover) {
                CancelChecks();
                CheckAfterSwitch(physicalDepartureAt, 0, 0);
            }
        }];
    if (!departureMonitor) waitingForDeparture = NO;
}

static CGEventRef RecoveryEvent(NSTimeInterval changedAt, NSUInteger attempt, CGPoint point) {
    BOOL recentExit = savedExit && exitAt >= changedAt - 1.25 && exitAt <= changedAt + 0.65;
    BOOL recentEnter = savedEnter && enterAt >= changedAt - 3 && enterAt <= changedAt + 0.25;
    BOOL departed = physicalDepartureAt > 0 &&
        physicalDepartureAt >= changedAt - 2 && physicalDepartureAt <= changedAt + 1.4;
    if (!recentExit && !recentEnter && !departed) return NULL;
    if (recentExit && attempt != 1) return CGEventCreateCopy(savedExit);
    // A lost exit can leave a hovered icon. Only reuse tracking metadata
    // from the current visit, and only after the move fallback failed.
    if (attempt == 2 && recentEnter) {
        CGEventRef event = CGEventCreateCopy(savedEnter);
        if (event) CGEventSetType(event, MouseExit);
        return event;
    }
    return CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, point, kCGMouseButtonLeft);
}

static void CheckLater(NSTimeInterval changedAt, NSUInteger attempt, NSUInteger retry, int milliseconds) {
    NSUInteger ticket = generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, milliseconds * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (ticket == generation) CheckAfterSwitch(changedAt, attempt, retry);
    });
}

static void CheckAfterSwitch(NSTimeInterval changedAt, NSUInteger attempt, NSUInteger retry) {
    if (!dockPID || ![settings boolForKey:@"autohide"]) {
        StopWatchingDeparture();
        return;
    }
    pending = ^(DockSnapshot snapshot) {
        if (snapshot.menu || ![settings boolForKey:@"autohide"]) {
            StopWatchingDeparture();
            return;
        }
        if (CGRectIsNull(snapshot.frame) || ButtonDown()) {
            if (retry < 2) CheckLater(changedAt, attempt, retry + 1, 90);
            return;
        }
        if (!Visible(snapshot.frame)) {
            StopWatchingDeparture();
            if (attempt) os_log(OS_LOG_DEFAULT, "Dock Fix: verified Dock is offscreen");
            else if (!retry && (savedExit || savedEnter) && changedAt - MAX(enterAt, exitAt) < 1.25)
                CheckLater(changedAt, 0, 1, 90);
            return;
        }
        if (attempt >= 3 || Now() - changedAt > 2) return;
        CGEventRef pointer = CGEventCreate(NULL);
        if (!pointer) return;
        CGPoint point = CGEventGetLocation(pointer);
        CFRelease(pointer);
        if (CGRectContainsPoint(CGRectInset(snapshot.frame, -16, -16), point)) {
            WatchDeparture(snapshot.frame, YES);
            return;
        }
        if (waitingForDeparture) {
            physicalDepartureAt = Now();
            StopWatchingDeparture();
        }
        CGEventRef event = RecoveryEvent(changedAt, attempt, point);
        if (!event) {
            if (retry < 2) CheckLater(changedAt, attempt, retry + 1, 90);
            return;
        }
        if (dockPID != CurrentDock() || !tap || !CGEventTapIsEnabled(tap) || !CGPreflightPostEventAccess()) {
            CFRelease(event);
            RefreshConnection(0);
            return;
        }
        CGEventSetLocation(event, point);
        CGEventSetTimestamp(event, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
        CGEventSetIntegerValueField(event, kCGEventSourceUserData, ReplayTag);
        CGEventPostToPid(dockPID, event);
        os_log(OS_LOG_DEFAULT, "Dock Fix: attempt %{public}lu sent %{public}s after %{public}ld ms",
               (unsigned long)attempt + 1, CGEventGetType(event) == MouseExit ? "exit" : "move",
               lround((Now() - changedAt) * 1000));
        CFRelease(event);
        CheckLater(changedAt, attempt + 1, 0, 350);
    };
    RunInspection();
}

static CGEventRef Observe(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context) {
    (void)proxy;
    (void)context;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        ResetTracking();
        if (tap) CGEventTapEnable(tap, true);
        return event;
    }
    if (CGEventGetIntegerValueField(event, kCGEventSourceUserData) == ReplayTag) return event;
    if (type == MouseExit) {
        ClearExit();
        savedExit = CGEventCreateCopy(event);
        exitAt = Now();
    } else if (type == MouseEnter) {
        ClearExit();
        if (savedEnter) CFRelease(savedEnter);
        savedEnter = CGEventCreateCopy(event);
        enterAt = Now();
        physicalDepartureAt = 0;
        if (waitingForDeparture) return event;
        CancelChecks();
        if (![settings boolForKey:@"autohide"]) return event;
        if (lastSwitch > 0 && enterAt - lastSwitch <= 0.65) {
            CheckAfterSwitch(enterAt, 0, 0);
            return event;
        }
        pending = ^(DockSnapshot snapshot) {
            if (!snapshot.menu && !CGRectIsNull(snapshot.frame)) {
                WatchDeparture(snapshot.frame, NO);
            }
        };
        RunInspection();
    }
    return event;
}

static void Disconnect(void) {
    attachment++;
    ResetTracking();
    if (processWatch) {
        dispatch_source_cancel(processWatch);
        processWatch = nil;
    }
    if (tapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, kCFRunLoopCommonModes);
        CFRelease(tapSource);
        tapSource = NULL;
    }
    if (tap) {
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        tap = NULL;
    }
    dockPID = 0;
}

static BOOL Attach(pid_t pid) {
    if (pid <= 0) return NO;
    CGEventMask events = CGEventMaskBit(MouseExit) | CGEventMaskBit(MouseEnter);
    tap = CGEventTapCreateForPid(pid, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly, events, Observe, NULL);
    if (!tap) return NO;
    tapSource = CFMachPortCreateRunLoopSource(NULL, tap, 0);
    if (!tapSource) return NO;
    CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    if (!CGEventTapIsEnabled(tap)) return NO;
    dockPID = pid;
    processWatch = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, pid, DISPATCH_PROC_EXIT, dispatch_get_main_queue());
    if (processWatch) {
        NSUInteger session = attachment;
        dispatch_source_set_event_handler(processWatch, ^{
            if (session != attachment) return;
            Disconnect();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                if (!dockPID) RefreshConnection(0);
            });
        });
        dispatch_activate(processWatch);
    }
    os_log(OS_LOG_DEFAULT, "Dock Fix: attached to Dock %{public}d", pid);
    return YES;
}

static void RefreshConnection(NSUInteger retry) {
    pid_t pid = CurrentDock();
    if (pid > 0 && dockPID == pid && tap && CFMachPortIsValid(tap) && CGEventTapIsEnabled(tap) &&
        CGPreflightPostEventAccess()) return;
    Disconnect();
    if (!AXIsProcessTrusted() || !CGPreflightPostEventAccess()) return;
    if (Attach(pid)) return;
    if (tap) Disconnect();
    if (retry >= 6) {
        os_log_error(OS_LOG_DEFAULT, "Dock Fix: waiting for Dock or event access");
        return;
    }
    NSUInteger session = attachment;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (100 << retry) * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (session == attachment) RefreshConnection(retry + 1);
    });
}

static void SpaceChanged(void) {
    RefreshConnection(0);
    generation++;
    pending = nil;
    // Keep an existing pointer monitor live while the first AX request runs.
    waitingForDeparture = departureMonitor != nil;
    lastSwitch = Now();
    CheckAfterSwitch(lastSwitch, 0, 0);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "--probe")) {
            dockPID = CurrentDock();
            fprintf(stdout, "accessibility=%d listen=%d post=%d dock_pid=%d\n",
                    AXIsProcessTrusted(), CGPreflightListenEventAccess(), CGPreflightPostEventAccess(), dockPID);
            return dockPID > 0 ? 0 : 1;
        }
        [NSApplication.sharedApplication setActivationPolicy:NSApplicationActivationPolicyAccessory];
        settings = [[NSUserDefaults alloc] initWithSuiteName:@"com.apple.dock"];
        inspectionQueue = dispatch_queue_create("local.docktrace.fix.accessibility", DISPATCH_QUEUE_SERIAL);
        NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
        [center addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
            (void)note;
            SpaceChanged();
        }];
        [center addObserverForName:NSWorkspaceDidLaunchApplicationNotification object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
            NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
            if ([app.bundleIdentifier isEqual:@"com.apple.dock"]) RefreshConnection(0);
        }];
        [center addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
            (void)note;
            RefreshConnection(0);
        }];
        [center addObserverForName:NSWorkspaceDidDeactivateApplicationNotification object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
            if (dockPID) return;
            NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
            if ([app.bundleIdentifier isEqual:@"com.apple.systempreferences"]) RefreshConnection(0);
        }];
        if (AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@YES})) {
            if (!CGPreflightPostEventAccess()) CGRequestPostEventAccess();
            RefreshConnection(0);
            if (!tap && !CGPreflightListenEventAccess()) CGRequestListenEventAccess();
        } else {
            os_log_error(OS_LOG_DEFAULT, "Dock Fix: waiting for Accessibility permission");
        }
    }
    [NSApplication.sharedApplication run];
    return 0;
}
