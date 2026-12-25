// Disposable Apple VM only. Exercise relative mouse movement through HID.
// Do not use absolute pointer injection to decide whether an edge is crossable.
#include <ApplicationServices/ApplicationServices.h>
#include <IOKit/hidsystem/IOHIDLib.h>
#include <IOKit/hidsystem/IOHIDShared.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

static atomic_bool running;
static atomic_int samples, transient, delivered, moves;
static CGRect hidden;

static CGPoint point(void) {
    CGEventRef event = CGEventCreate(NULL);
    if (!event) exit(10);
    CGPoint p = CGEventGetLocation(event);
    CFRelease(event);
    return p;
}

static void *observe(void *context) {
    while (running) {
        if (CGRectContainsPoint(hidden, point())) transient++;
        samples++;
        usleep(450);
    }
    return NULL;
}

static CGEventRef auditMotion(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context) {
    if (type != kCGEventMouseMoved || !event) exit(11);
    moves++;
    if (CGRectContainsPoint(hidden, CGEventGetLocation(event))) delivered++;
    return event;
}

static void relative(io_connect_t hid, int x, int y) {
    NXEventData data = {0};
    data.mouseMove.dx = x;
    data.mouseMove.dy = y;
    IOGPoint change = {x,y};
    if (IOHIDPostEvent(hid, NX_MOUSEMOVED, change, &data, kNXEventDataVersion,
                       0, kIOHIDPostHIDManagerEvent) != KERN_SUCCESS) exit(12);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, .028, false);
}

int main(int argc, char **argv) {
    char model[128] = {0};
    size_t length = sizeof(model);
    if (argc != 2 || sysctlbyname("hw.model", model, &length, NULL, 0)
        || strncmp(model, "VirtualMac", 10) || !CGPreflightPostEventAccess()) return 3;
    CGDirectDisplayID main = CGMainDisplayID(), id = (CGDirectDisplayID)strtoul(argv[1], NULL, 10);
    if (!CGDisplayIsActive(id) || CGDisplayIsMain(id) || CGDisplayVendorNumber(id) != 0x7664
        || CGDisplayModelNumber(id) != 0x7265 || CGDisplaySerialNumber(id) >> 16 != 0x5649) return 4;
    CGRect screen = CGDisplayBounds(main);
    int w = CGRectGetMaxX(screen), h = CGRectGetMaxY(screen);
    hidden = CGDisplayBounds(id);
    if (hidden.origin.x != w || hidden.origin.y != h) return 5;

    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass));
    io_connect_t hid;
    if (!service || IOServiceOpen(service, mach_task_self(), kIOHIDParamConnectType, &hid)) return 6;
    IOObjectRelease(service);
    CFMachPortRef tap = CGEventTapCreate(kCGAnnotatedSessionEventTap, kCGTailAppendEventTap,
        kCGEventTapOptionListenOnly, CGEventMaskBit(kCGEventMouseMoved), auditMotion, NULL);
    if (!tap) return 7;
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(NULL, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopDefaultMode);

    CGPoint center = {w/2,h/2};
    CGWarpMouseCursorPosition(center);
    usleep(150000);
    relative(hid, 1, 1);
    usleep(250000);
    CGPoint before = point();
    relative(hid, 10, 10);
    usleep(120000);
    CGPoint after = point();
    if (after.x - before.x < 1 || after.y - before.y < 1) return 8;

    pthread_t thread;
    running = true;
    if (pthread_create(&thread, NULL, observe, NULL)) return 9;
    const int paths[][4] = {
        {6,260,12,0}, {260,6,0,12}, {8,8,1,1}, {8,8,3,3}, {8,8,13,13}, {2,2,9,9},
        {5,2,7,5}, {2,6,5,8}, {9,16,40,40}, {12,85,60,12}, {6,6,-2,-2}
    };
    int trials = 0, entered = 0;
    for (size_t i = 0; i < sizeof(paths)/sizeof(paths[0]); ++i) {
        for (int repeat = 0; repeat < 4; ++repeat) {
            CGPoint start = {w - paths[i][0], h - paths[i][1]};
            CGWarpMouseCursorPosition(start);
            usleep(65000);
            CGPoint here = point();
            if (fabs(here.x - start.x) > 2 || fabs(here.y - start.y) > 2) return 13;
            trials++;
            for (int j = 0; j < 10; ++j) {
                relative(hid, paths[i][2], paths[i][3]);
                if (!CGRectContainsPoint(screen, point())) { entered++; break; }
            }
        }
    }
    // However far the mouse was pushed past the corner, the pointer has to come back at once.
    int pulls = 0;
    for (int pushes = 5; pushes <= 45; pushes += 20) {
        CGPoint start = {w - 40, h - 40};
        CGWarpMouseCursorPosition(start);
        usleep(65000);
        for (int j = 0; j < pushes; ++j) relative(hid, 20, 20);
        int n = 0;
        do { relative(hid, -20, -20); n++; } while (n < 60 && point().x > w - 5);
        if (n > pulls) pulls = n;
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, .15, false);
    running = false;
    pthread_join(thread, NULL);
    CGWarpMouseCursorPosition(center);
    IOServiceClose(hid);
    printf("{\"trials\":%d,\"entered\":%d,\"received\":%d,\"deliveredOutside\":%d,\"samples\":%d,\"rawOutside\":%d,\"pulls\":%d}\n",
           trials, entered, (int)moves, (int)delivered, (int)samples, (int)transient, pulls);
    return (moves < trials || entered || delivered || !samples || pulls > 2) ? 14 : 0;
}
