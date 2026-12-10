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

static void ax_require_trusted(bool prompt) {
  const void *keys[] = { kAXTrustedCheckOptionPrompt };
  const void *values[] = { prompt ? kCFBooleanTrue : kCFBooleanFalse };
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

// Returns the visible children of the app's menubar, or NULL. When
// out_menubar is non-NULL and this function succeeds, the caller owns the
// returned *out_menubar reference alongside the children array.
static CFArrayRef ax_copy_menu_items(AXUIElementRef app,
                                     bool prompt,
                                     AXUIElementRef *out_menubar) {
  if (out_menubar) *out_menubar = NULL;
  CFTypeRef menubar = NULL;
  CFTypeRef children = NULL;
  AXError error = AXUIElementCopyAttributeValue(app,
                                                kAXMenuBarAttribute,
                                                &menubar);
  if (error != kAXErrorSuccess || !menubar) {
    if (menubar) CFRelease(menubar);
    if (error == kAXErrorAPIDisabled) ax_require_trusted(prompt);
    return NULL;
  }
  if (CFGetTypeID(menubar) == AXUIElementGetTypeID()) {
    error = AXUIElementCopyAttributeValue((AXUIElementRef)menubar,
                                          kAXVisibleChildrenAttribute,
                                          &children);
  } else {
    error = kAXErrorFailure;
  }
  if (error != kAXErrorSuccess || !children
      || CFGetTypeID(children) != CFArrayGetTypeID()) {
    if (children) CFRelease(children);
    CFRelease(menubar);
    return NULL;
  }
  if (out_menubar) {
    *out_menubar = (AXUIElementRef)menubar;
  } else {
    CFRelease(menubar);
  }
  return (CFArrayRef)children;
}

static bool ax_is_item_selected(AXUIElementRef item) {
  CFTypeRef selected = NULL;
  AXError error = AXUIElementCopyAttributeValue(item,
                                                kAXSelectedAttribute,
                                                &selected);
  bool is_open = error == kAXErrorSuccess && selected == kCFBooleanTrue;
  if (selected) CFRelease(selected);
  return is_open;
}

static AXUIElementRef ax_copy_open_menu_item(AXUIElementRef menubar,
                                             CFArrayRef children) {
  CFTypeRef selected_children = NULL;
  AXError error = AXUIElementCopyAttributeValue(menubar,
                                                kAXSelectedChildrenAttribute,
                                                &selected_children);
  if (error == kAXErrorSuccess && selected_children
      && CFGetTypeID(selected_children) == CFArrayGetTypeID()) {
    AXUIElementRef open_item = NULL;
    if (CFArrayGetCount((CFArrayRef)selected_children) > 0) {
      CFTypeRef first =
          CFArrayGetValueAtIndex((CFArrayRef)selected_children, 0);
      if (first && CFGetTypeID(first) == AXUIElementGetTypeID()) {
        open_item = (AXUIElementRef)CFRetain(first);
      }
    }
    CFRelease(selected_children);
    return open_item;
  }
  if (selected_children) CFRelease(selected_children);

  CFIndex count = CFArrayGetCount(children);
  for (CFIndex i = 0; i < count; ++i) {
    CFTypeRef item = CFArrayGetValueAtIndex(children, i);
    if (item && CFGetTypeID(item) == AXUIElementGetTypeID()
        && ax_is_item_selected((AXUIElementRef)item)) {
      return (AXUIElementRef)CFRetain(item);
    }
  }
  return NULL;
}

static bool ax_select_menu_option(AXUIElementRef app, int id) {
  AXUIElementRef menubar = NULL;
  CFArrayRef children = ax_copy_menu_items(app, true, &menubar);
  if (!children) return false;

  bool ok = false;
  CFIndex count = CFArrayGetCount(children);
  if (id >= 0 && (CFIndex)id < count) {
    CFTypeRef raw_target = CFArrayGetValueAtIndex(children, (CFIndex)id);
    if (raw_target && CFGetTypeID(raw_target) == AXUIElementGetTypeID()) {
      AXUIElementRef target = (AXUIElementRef)raw_target;
      AXUIElementRef open_item = ax_copy_open_menu_item(menubar, children);
      if (open_item != NULL && CFEqual(open_item, target)) {
        ok = AXUIElementPerformAction(open_item, kAXCancelAction)
             == kAXErrorSuccess;
      } else {
        if (open_item != NULL) {
          AXUIElementPerformAction(open_item, kAXCancelAction);
          for (int attempt = 0; attempt < 15; ++attempt) {
            if (!ax_is_item_selected(open_item)) break;
            usleep(10000);
          }
        }
        ok = AXUIElementPerformAction(target, kAXPressAction)
             == kAXErrorSuccess;
      }
      if (open_item) CFRelease(open_item);
    }
  }
  CFRelease(menubar);
  CFRelease(children);
  return ok;
}

// Prints one line per menubar child so line i always maps to child i, which
// `-s i` clicks; embedded CR/LF are scrubbed to spaces, and an untitled or
// empty title prints a single space because the Lua side skips empty lines.
static void ax_print_title_line(CFStringRef title) {
  bool printed = false;
  if (title) {
    CFIndex capacity = CFStringGetMaximumSizeForEncoding(
                           CFStringGetLength(title),
                           kCFStringEncodingUTF8)
                       + 1;
    char *buffer = capacity > 0 ? malloc((size_t)capacity) : NULL;
    if (buffer
        && CFStringGetCString(title, buffer, capacity, kCFStringEncodingUTF8)
        && buffer[0] != '\0') {
      for (char *cursor = buffer; *cursor != '\0'; ++cursor) {
        if (*cursor == '\r' || *cursor == '\n') *cursor = ' ';
      }
      printf("%s\n", buffer);
      printed = true;
    }
    free(buffer);
    CFRelease(title);
  }
  if (!printed) printf(" \n");
}

static bool ax_print_menu_options(AXUIElementRef app) {
  CFArrayRef children = ax_copy_menu_items(app, false, NULL);
  if (!children) return false;

  CFIndex count = CFArrayGetCount(children);
  for (CFIndex i = 1; i < count; ++i) {
    CFTypeRef item = CFArrayGetValueAtIndex(children, i);
    CFStringRef title = (item && CFGetTypeID(item) == AXUIElementGetTypeID())
                            ? ax_get_title((AXUIElementRef)item)
                            : NULL;
    ax_print_title_line(title);
  }
  CFRelease(children);
  return true;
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
  if (!app) return 1;

  bool ok = list ? ax_print_menu_options(app) : ax_select_menu_option(app, id);
  CFRelease(app);
  return ok ? 0 : 1;
}
