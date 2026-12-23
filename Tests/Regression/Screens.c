// Disposable Apple VM only.
// "watch ID" prints every place a display has been until stdin closes.
// "corner br" pushes the pointer into a corner of the primary display, as a mouse would.
#include <ApplicationServices/ApplicationServices.h>
#include <IOKit/hidsystem/IOHIDLib.h>
#include <IOKit/hidsystem/IOHIDShared.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

static void changed(CGDirectDisplayID id, CGDisplayChangeSummaryFlags flags, void *context) {}

static int watch(CGDirectDisplayID id) {
    CGRect last = CGRectNull;
    struct pollfd input = {STDIN_FILENO, POLLIN, 0};
    // Without a run loop WindowServer waits for this process at every display change.
    CGDisplayRegisterReconfigurationCallback(changed, NULL);
    setvbuf(stdout, NULL, _IONBF, 0);
    printf("[");
    while (poll(&input, 1, 0) == 0) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, .001, false);
        CGRect now = CGDisplayBounds(id);
        if (CGRectEqualToRect(now, last)) continue;
        printf("%s[%.0f,%.0f]", CGRectIsNull(last) ? "" : ",", now.origin.x, now.origin.y);
        last = now;
    }
    printf("]\n");
    return 0;
}

static int corner(const char *name) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass));
    io_connect_t hid;
    if (!service || IOServiceOpen(service, mach_task_self(), kIOHIDParamConnectType, &hid)) return 6;
    CGDirectDisplayID main = CGMainDisplayID();
    CGRect r = CGDisplayBounds(main);
    int x = strchr(name, 'r') ? 1 : -1, y = name[0] == 'b' ? 1 : -1;
    CGPoint start = {x > 0 ? CGRectGetMaxX(r) - 180 : 180, y > 0 ? CGRectGetMaxY(r) - 180 : 180};
    CGWarpMouseCursorPosition(start);
    usleep(300000);
    for (int i = 0; i < 40; i++) {
        NXEventData data = {0};
        data.mouseMove.dx = 12 * x;
        data.mouseMove.dy = 12 * y;
        IOGPoint change = {12 * x, 12 * y};
        if (IOHIDPostEvent(hid, NX_MOUSEMOVED, change, &data, kNXEventDataVersion, 0, kIOHIDPostHIDManagerEvent) != KERN_SUCCESS) return 12;
        usleep(12000);
    }
    sleep(1);
    CGWarpMouseCursorPosition(CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r)));
    return 0;
}

int main(int argc, char **argv) {
    char model[128] = {0};
    size_t length = sizeof(model);
    if (argc != 3 || sysctlbyname("hw.model", model, &length, NULL, 0) || strncmp(model, "VirtualMac", 10)) return 3;
    return strcmp(argv[1], "watch") ? corner(argv[2]) : watch((CGDirectDisplayID)strtoul(argv[2], NULL, 10));
}
