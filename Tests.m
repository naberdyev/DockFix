// Compile as a separate executable. No event is sent to a running application.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <assert.h>

static unsigned posts;
static BOOL pressed;
static CGEventType posted;
static void Capture(pid_t pid, CGEventRef event) {
    assert(pid > 0);
    posted = CGEventGetType(event);
    posts++;
}

#define CGEventPostToPid Capture
#define CGEventSourceButtonState(source, button) (pressed)
// The application still checks the actual Dock PID. Intercept all output and
// supply an enabled tap and a pointer away from the test Dock.
#define CGEventTapIsEnabled(port) true
#define CFMachPortIsValid(port) true
#define CGPreflightPostEventAccess() true
#define CGEventGetLocation(event) CGPointMake(300, 60)
#define main DockFixMain
#import "DockFix.m"
#undef main
#undef CGEventGetLocation
#undef CGPreflightPostEventAccess
#undef CFMachPortIsValid
#undef CGEventTapIsEnabled
#undef CGEventSourceButtonState
#undef CGEventPostToPid

static void Track(CGEventType type, int64_t tag) {
    CGEventRef event = CGEventCreate(NULL);
    assert(event);
    CGEventSetType(event, type);
    CGEventSetIntegerValueField(event, kCGEventSourceUserData, tag);
    Observe(NULL, type, event, NULL);
    CFRelease(event);
}

static void ExpectEvent(NSTimeInterval time, unsigned attempt, CGEventType type) {
    CGEventRef event = RecoveryEvent(time, attempt, CGPointMake(100, 100));
    assert(event && CGEventGetType(event) == type);
    CFRelease(event);
}

static void TestTracking(void) {
    inspecting = YES; // Hold the AX worker while simulating input order.
    Track(MouseExit, 0);
    NSTimeInterval trigger = exitAt;
    ExpectEvent(trigger, 0, MouseExit);
    ExpectEvent(trigger, 1, kCGEventMouseMoved);
    ExpectEvent(trigger, 2, MouseExit);
    assert(!RecoveryEvent(trigger + 2, 0, CGPointZero));
    Track(MouseExit, ReplayTag);
    assert(exitAt == trigger);
    Track(MouseEnter, 0);
    assert(!savedExit);
    ExpectEvent(enterAt, 0, kCGEventMouseMoved);
    ExpectEvent(enterAt, 2, MouseExit);
    physicalDepartureAt = enterAt + 10;
    ExpectEvent(physicalDepartureAt, 2, kCGEventMouseMoved);
    waitingForDeparture = YES;
    Track(MouseEnter, 0);
    assert(waitingForDeparture);
    ResetTracking();
    assert(!waitingForDeparture && !savedExit && !savedEnter && !pending && !physicalDepartureAt);
    lastSwitch = Now();
    Track(MouseEnter, 0);
    assert(pending);
    ResetTracking();
    inspecting = NO;
}

static void TestGeometry(void) {
    CGRect display = CGRectMake(0, 0, 1710, 1107);
    assert(OnScreen(CGRectMake(147, 1019, 1416, 88), display, @"bottom"));
    CGRect hidden = CGRectMake(147, 1107, 1416, 88);
    assert(!OnScreen(hidden, display, @"bottom"));
    assert(!OnScreen(hidden, CGRectOffset(display, 0, 1107), @"bottom"));
    assert(OnScreen(CGRectMake(-1710, 80, 88, 950), CGRectOffset(display, -1710, 0), @"left"));
    assert(OnScreen(CGRectMake(1622, 80, 88, 950), display, @"right"));
}

static void TestGuards(void) {
    inspecting = YES;
    dockPID = CurrentDock();
    assert(dockPID > 0);
    tap = (CFMachPortRef)&posts; // opaque sentinel only while API calls are mocked
    Track(MouseExit, 0);
    CheckAfterSwitch(exitAt, 0, 0);
    assert(pending);
    SnapshotHandler check = pending;
    pending = nil;
    CGRect frame = CGRectMake(100, CGDisplayBounds(CGMainDisplayID()).size.height - 80, 1100, 80);
    check((DockSnapshot){frame, NO});
    assert(posts == 1 && posted == MouseExit);
    check((DockSnapshot){frame, YES});
    pressed = YES;
    check((DockSnapshot){frame, NO});
    pressed = NO;
    CheckAfterSwitch(exitAt, 3, 0);
    assert(pending);
    pending((DockSnapshot){frame, NO});
    assert(posts == 1);
    Track(MouseEnter, 0);
    enterAt -= 10;
    WatchDeparture(frame, NO);
    assert(departureMonitor);
    SpaceChanged();
    assert(waitingForDeparture && pending);
    // Cursor left during AX lookup. The enter alone is too old to qualify.
    pending((DockSnapshot){frame, NO});
    assert(posts == 2 && posted == kCGEventMouseMoved && !departureMonitor);
    tap = NULL;
    NSUInteger oldGeneration = generation;
    Disconnect();
    assert(generation != oldGeneration && !pending && !dockPID && !savedExit);
    inspecting = NO;
}

static void TestStaleInspection(void) {
    inspectionQueue = dispatch_queue_create("local.test.inspect", DISPATCH_QUEUE_SERIAL);
    dockPID = getpid();
    __block BOOL delivered = NO;
    pending = ^(DockSnapshot snapshot) { (void)snapshot; delivered = YES; };
    RunInspection();
    assert(inspecting);
    Disconnect();
    NSTimeInterval deadline = Now() + 2;
    while (inspecting && Now() < deadline) {
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    assert(!inspecting && !delivered);
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        settings = [[NSUserDefaults alloc] initWithSuiteName:@"local.dockfix.tests"];
        [settings registerDefaults:@{@"autohide": @YES, @"orientation": @"bottom"}];
        dockPID = 123;
        TestGeometry();
        TestTracking();
        TestGuards();
        TestStaleInspection();
        puts("PASS: tracking, fallbacks, stale events, menus, dragging, retry limit, displays, disconnect");
    }
    return 0;
}
