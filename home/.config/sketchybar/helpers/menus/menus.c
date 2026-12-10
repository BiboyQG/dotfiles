#include <ApplicationServices/ApplicationServices.h>

#include <errno.h>
#include <limits.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern CFTypeRef _LSCopyFrontApplication(int session_id) CF_RETURNS_RETAINED;
extern CFTypeRef _LSCopyApplicationInformationItem(
    int session_id,
    CFTypeRef asn,
    CFStringRef key) CF_RETURNS_RETAINED;
extern const CFStringRef _kLSPIDKey;

static void ax_set_messaging_timeout(void) {
  // The default messaging timeout is about 6 s per call, so an unresponsive
  // app would block the bar's menu query; a timeout set on the system-wide
  // element applies to every element that does not set its own.
  AXUIElementRef system_wide = AXUIElementCreateSystemWide();
  if (system_wide) {
    AXUIElementSetMessagingTimeout(system_wide, 1.0f);
    CFRelease(system_wide);
  }
}

static void ax_require_trusted(void) {
  const void *keys[] = { kAXTrustedCheckOptionPrompt };
  const void *values[] = { kCFBooleanTrue };
  CFDictionaryRef options = CFDictionaryCreate(
      kCFAllocatorDefault,
      keys,
      values,
      sizeof(keys) / sizeof(*keys),
      &kCFCopyStringDictionaryKeyCallBacks,
      &kCFTypeDictionaryValueCallBacks);
  if (!options) exit(1);

  bool trusted = AXIsProcessTrustedWithOptions(options);
  CFRelease(options);
  if (!trusted) exit(1);
}

static CFStringRef ax_get_title(AXUIElementRef element) {
  CFTypeRef title = NULL;
  AXError error = AXUIElementCopyAttributeValue(element,
                                                kAXTitleAttribute,
                                                &title);
  if (error != kAXErrorSuccess || !title
      || CFGetTypeID(title) != CFStringGetTypeID()) {
    if (title) CFRelease(title);
    return NULL;
  }
  return (CFStringRef)title;
}

// Returns the visible children of the app's menubar, or NULL. The children
// hold their own references, so the menubar is released before returning.
static CFArrayRef ax_copy_menu_items(AXUIElementRef app) {
  CFTypeRef menubar = NULL;
  CFTypeRef children = NULL;
  AXError error = AXUIElementCopyAttributeValue(app,
                                                kAXMenuBarAttribute,
                                                &menubar);
  if (error != kAXErrorSuccess || !menubar) {
    if (menubar) CFRelease(menubar);
    ax_require_trusted();
    return NULL;
  }
  if (CFGetTypeID(menubar) == AXUIElementGetTypeID()) {
    error = AXUIElementCopyAttributeValue((AXUIElementRef)menubar,
                                          kAXVisibleChildrenAttribute,
                                          &children);
  } else {
    error = kAXErrorFailure;
  }
  CFRelease(menubar);
  if (children
      && (error != kAXErrorSuccess
          || CFGetTypeID(children) != CFArrayGetTypeID())) {
    CFRelease(children);
    children = NULL;
  }
  return (CFArrayRef)children;
}

static bool ax_select_menu_option(AXUIElementRef app, int id) {
  CFArrayRef children = ax_copy_menu_items(app);
  if (!children) return false;

  CFIndex count = CFArrayGetCount(children);
  bool found = id >= 0 && (CFIndex)id < count;
  if (found) {
    AXUIElementRef target =
        (AXUIElementRef)CFArrayGetValueAtIndex(children, (CFIndex)id);
    if (!target) {
      CFRelease(children);
      return false;
    }
    AXUIElementRef open_item = NULL;
    for (CFIndex i = 0; i < count; ++i) {
      AXUIElementRef item = (AXUIElementRef)CFArrayGetValueAtIndex(children, i);
      if (!item) continue;
      CFTypeRef selected = NULL;
      AXError error = AXUIElementCopyAttributeValue(item,
                                                    kAXSelectedAttribute,
                                                    &selected);
      bool is_open = error == kAXErrorSuccess && selected == kCFBooleanTrue;
      if (selected) CFRelease(selected);
      if (is_open) {
        open_item = item;
        break;
      }
    }
    if (open_item != NULL && CFEqual(open_item, target)) {
      AXUIElementPerformAction(open_item, kAXCancelAction);
      CFRelease(children);
      return true;
    }
    if (open_item) {
      AXUIElementPerformAction(open_item, kAXCancelAction);
      usleep(150000);
    }
    AXUIElementPerformAction(target, kAXPressAction);
  }
  CFRelease(children);
  return found;
}

// Prints one line per menubar child so line i always maps to child i, which
// `-s i` clicks; an untitled or empty title prints a single space because the
// Lua side skips empty lines.
static void ax_print_title_line(CFStringRef title) {
  bool printed = false;
  if (title) {
    CFIndex capacity = CFStringGetMaximumSizeForEncoding(
                           CFStringGetLength(title),
                           kCFStringEncodingUTF8)
                       + 1;
    char *buffer = malloc((size_t)capacity);
    if (buffer
        && CFStringGetCString(title, buffer, capacity, kCFStringEncodingUTF8)
        && buffer[0] != '\0') {
      printf("%s\n", buffer);
      printed = true;
    }
    free(buffer);
    CFRelease(title);
  }
  if (!printed) printf(" \n");
}

static void ax_print_menu_options(AXUIElementRef app) {
  CFArrayRef children = ax_copy_menu_items(app);
  if (!children) return;

  CFIndex count = CFArrayGetCount(children);
  for (CFIndex i = 1; i < count; ++i) {
    AXUIElementRef item = (AXUIElementRef)CFArrayGetValueAtIndex(children, i);
    ax_print_title_line(ax_get_title(item));
  }
  CFRelease(children);
}

static AXUIElementRef ax_get_front_app(void) {
  CFTypeRef asn = _LSCopyFrontApplication(-2);
  if (!asn) return NULL;

  CFTypeRef pid_value = _LSCopyApplicationInformationItem(-2, asn, _kLSPIDKey);
  CFRelease(asn);
  if (!pid_value) return NULL;

  int pid_number = 0;
  bool ok = CFGetTypeID(pid_value) == CFNumberGetTypeID()
            && CFNumberGetValue((CFNumberRef)pid_value,
                                kCFNumberIntType,
                                &pid_number)
            && pid_number > 0;
  CFRelease(pid_value);
  if (!ok) return NULL;
  return AXUIElementCreateApplication((pid_t)pid_number);
}

static bool parse_menu_index(const char *text, int *id) {
  char *end = NULL;
  errno = 0;
  long value = strtol(text, &end, 10);
  if (errno != 0 || end == text || *end != '\0' || value < 0
      || value > INT_MAX) {
    return false;
  }
  *id = (int)value;
  return true;
}

int main(int argc, char **argv) {
  int id = 0;
  bool list = argc == 2 && strcmp(argv[1], "-l") == 0;
  bool select = argc == 3 && strcmp(argv[1], "-s") == 0
                && parse_menu_index(argv[2], &id);
  if (!list && !select) {
    fprintf(stderr, "Usage: %s [-l | -s <index>]\n", argv[0]);
    return 2;
  }

  ax_set_messaging_timeout();
  AXUIElementRef app = ax_get_front_app();
  if (!app) {
    ax_require_trusted();
    return 1;
  }

  bool ok = true;
  if (list) {
    ax_print_menu_options(app);
  } else {
    ok = ax_select_menu_option(app, id);
  }
  CFRelease(app);
  return ok ? 0 : 1;
}
