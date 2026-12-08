// A shared object that ships inside the HAP, so the platform treats it as signed
// application code. The strategy probe dlopens it by soname and by absolute path
// and calls into it; if that works, shipping the runtime libraries inside the HAP
// is a viable alternative to mapping them out of the sandbox.

extern "C" int hsl_helper_value(void) {
    return 42;
}
