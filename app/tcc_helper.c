// tcc-grant-helper: record or remove a TCC permission for an app bundle, run as the logged-in user.
// Uses the same private TCCAccessSetForBundle call as the 1401 helper; the prompt that used to
// appear is disabled on this machine (amfi=0x80), so the decision has to be written explicitly.
//
//   tcc-grant-helper <camera|microphone> <path/to/App.app> [allow|deny]
// Prints {"ok":true,"service":"...","bundle":"..."} and exits 0 on success.
// With no third argument it allows, so old callers keep working.
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

typedef Boolean (*TCCAccessSetForBundleFn)(CFStringRef service, CFBundleRef bundle, Boolean prompt);

static void printResult(Boolean ok, const char *service, const char *bundle, const char *why) {
    printf("{\"ok\":%s,\"service\":\"%s\",\"bundle\":\"%s\",\"why\":\"%s\"}\n",
           ok ? "true" : "false", service ? service : "", bundle ? bundle : "", why ? why : "");
}

int main(int argc, char **argv) {
    if (argc != 3 && argc != 4) {
        printResult(false, "", "", "usage: tcc-grant-helper <camera|microphone> <app path> [allow|deny]");
        return 2;
    }

    const char *service = NULL;
    if (strcmp(argv[1], "camera") == 0) service = "kTCCServiceCamera";
    else if (strcmp(argv[1], "microphone") == 0 || strcmp(argv[1], "mic") == 0) service = "kTCCServiceMicrophone";
    else {
        printResult(false, argv[1], "", "unknown service");
        return 2;
    }

    Boolean allow = true;
    if (argc == 4) {
        if (strcmp(argv[3], "allow") == 0) allow = true;
        else if (strcmp(argv[3], "deny") == 0) allow = false;
        else {
            printResult(false, service, "", "third argument must be allow or deny");
            return 2;
        }
    }

    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault, (const UInt8 *)argv[2], (CFIndex)strlen(argv[2]), true);
    CFBundleRef bundle = url ? CFBundleCreate(kCFAllocatorDefault, url) : NULL;
    if (url) CFRelease(url);
    if (!bundle || !CFBundleGetIdentifier(bundle)) {
        if (bundle) CFRelease(bundle);
        printResult(false, service, "", "not an app bundle with an identifier");
        return 2;
    }

    char bundleID[512] = {0};
    CFStringRef bundleRef = CFBundleGetIdentifier(bundle);
    if (bundleRef) CFStringGetCString(bundleRef, bundleID, sizeof(bundleID), kCFStringEncodingUTF8);

    void *framework = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_LAZY);
    TCCAccessSetForBundleFn setForBundle = framework
        ? (TCCAccessSetForBundleFn)dlsym(framework, "TCCAccessSetForBundle") : NULL;
    if (!setForBundle) {
        if (framework) dlclose(framework);
        CFRelease(bundle);
        printResult(false, service, bundleID, "TCCAccessSetForBundle not found in this macOS");
        return 3;
    }

    CFStringRef serviceRef = CFStringCreateWithCString(kCFAllocatorDefault, service, kCFStringEncodingUTF8);
    Boolean ok = serviceRef ? setForBundle(serviceRef, bundle, allow) : false;
    if (serviceRef) CFRelease(serviceRef);
    CFRelease(bundle);
    dlclose(framework);
    printResult(ok, service, bundleID, ok ? "" : "macOS refused the change");
    return ok ? 0 : 1;
}
