/* Tiny TLSDESC exercising library for the loader test. */
__thread int hsl_tls_counter __attribute__((tls_model("global-dynamic")));
__thread int hsl_tls_other __attribute__((tls_model("global-dynamic")));

int hsl_tls_bump(int delta) {
    hsl_tls_counter += delta;
    hsl_tls_other = hsl_tls_counter * 2;
    return hsl_tls_counter + hsl_tls_other;
}
