// Prints superclass chains, selectors, and optional protocol methods from Mac Catalyst's ObjC runtime.
// Output: S/I/C/P/PP/PO/MISSING/UNLOADED (TSV). Leading `+path` loads linked libraries first.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/runtime.h>

static NSMutableSet<NSString *> *printedClasses, *printedProtocols;

static void printMethods(Class cls, const char *kind, const char *name) {
    unsigned int n = 0;
    Method *methods = class_copyMethodList(cls, &n);
    for (unsigned int i = 0; i < n; i++) printf("%s\t%s\t%s\n", kind, name, sel_getName(method_getName(methods[i])));
    free(methods);
}

static void printProtocol(Protocol *protocol) {
    NSString *name = @(protocol_getName(protocol));
    if ([printedProtocols containsObject:name]) return;
    [printedProtocols addObject:name];
    for (int inst = 0; inst < 2; inst++) {
        unsigned int n = 0;
        struct objc_method_description *descs = protocol_copyMethodDescriptionList(protocol, NO, inst, &n);
        for (unsigned int i = 0; i < n; i++) printf("PO\t%s\t%s\t%s\n", name.UTF8String, inst ? "i" : "c", sel_getName(descs[i].name));
        free(descs);
    }
    unsigned int n = 0;
    Protocol *__unsafe_unretained *parents = protocol_copyProtocolList(protocol, &n);
    for (unsigned int i = 0; i < n; i++) { printf("PP\t%s\t%s\n", name.UTF8String, protocol_getName(parents[i])); printProtocol(parents[i]); }
    free(parents);
}

static void printClass(Class cls) {
    for (; cls; cls = class_getSuperclass(cls)) {
        NSString *name = @(class_getName(cls));
        if ([printedClasses containsObject:name]) return;
        [printedClasses addObject:name];
        Class sup = class_getSuperclass(cls);
        printf("S\t%s\t%s\n", name.UTF8String, sup ? class_getName(sup) : "-");
        printMethods(cls, "I", name.UTF8String);
        printMethods(object_getClass(cls), "C", name.UTF8String);
        unsigned int n = 0;
        Protocol *__unsafe_unretained *protos = class_copyProtocolList(cls, &n);
        for (unsigned int i = 0; i < n; i++) { printf("P\t%s\t%s\n", name.UTF8String, protocol_getName(protos[i])); printProtocol(protos[i]); }
        free(protos);
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        printedClasses = [NSMutableSet set]; printedProtocols = [NSMutableSet set];
        dlopen("/usr/lib/swift/libswiftCore.dylib", RTLD_NOW);
        for (int i = 1; i < argc; i++) {
            if (argv[i][0] != '+') continue;
            const char *path = argv[i] + 1;
            if (!dlopen([@"/System/iOSSupport" stringByAppendingString:@(path)].fileSystemRepresentation, RTLD_NOW) && !dlopen(path, RTLD_NOW))
                printf("UNLOADED\t%s\n", path);
        }
        for (int i = 1; i < argc; i++) {
            if (argv[i][0] == '+') continue;
            Class cls = objc_getClass(argv[i]);
            cls ? printClass(cls) : (void)printf("MISSING\t%s\n", argv[i]);
        }
    }
    return 0;
}
