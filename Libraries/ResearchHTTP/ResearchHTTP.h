#pragma once
#include <arpa/inet.h>
#include <curl/curl.h>
#include <pthread.h>
#include <string.h>

// Check the actual candidate chosen by libcurl, including fallback addresses.
// This client deliberately uses only IPv4 and never follows a redirect.
static inline int research_public_ipv4(uint32_t ip) {
    uint32_t first = ip >> 24, pair = ip >> 16;
    return first != 0 && first != 10 && first != 127 && first < 224
        && (ip >> 22) != 0x191 && pair != 0xa9fe && (ip >> 20) != 0xac1
        && (ip >> 8) != 0xc00000 && (ip >> 8) != 0xc00002 && (ip >> 8) != 0xc05863
        && pair != 0xc0a8 && pair != 0xc612 && pair != 0xc613
        && (ip >> 8) != 0xc63364 && (ip >> 8) != 0xcb0071;
}

typedef struct {
    unsigned char *output;
    size_t capacity;
    size_t length;
    int blocked;
    int (*cancelled)(void);
} ResearchTransfer;

static curl_socket_t research_open(void *context, curlsocktype purpose, struct curl_sockaddr *candidate) {
    struct sockaddr_in address;
    if (purpose == CURLSOCKTYPE_IPCXN && candidate->family == AF_INET &&
        candidate->addrlen == sizeof(address) && candidate->socktype == SOCK_STREAM) {
        memcpy(&address, &candidate->addr, sizeof(address));
        if (ntohs(address.sin_port) == 443 && research_public_ipv4(ntohl(address.sin_addr.s_addr)))
            return socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    }
    ((ResearchTransfer *)context)->blocked = 1;
    return CURL_SOCKET_BAD;
}

static size_t research_write(char *bytes, size_t width, size_t count, void *raw) {
    ResearchTransfer *transfer = (ResearchTransfer *)raw;
    if (!width || count > (transfer->capacity - transfer->length) / width) return 0;
    memcpy(transfer->output + transfer->length, bytes, width * count);
    transfer->length += width * count;
    return width * count;
}

static int research_progress(void *raw, curl_off_t a, curl_off_t b, curl_off_t c, curl_off_t d) {
    return ((ResearchTransfer *)raw)->cancelled();
}

static pthread_once_t research_once = PTHREAD_ONCE_INIT;
static CURLcode research_initialized = CURLE_FAILED_INIT;
static void research_initialize(void) { research_initialized = curl_global_init(CURL_GLOBAL_DEFAULT); }

static inline long research_fetch(const char *url, ResearchTransfer *transfer, int json) {
    pthread_once(&research_once, research_initialize);
    if (research_initialized != CURLE_OK) return -1;
    CURL *client = curl_easy_init();
    if (!client) return -1;
    long result = -1;
    size_t len = 0;
    char *mime = NULL;
    #define SET(key, value) if (curl_easy_setopt(client, key, value) != CURLE_OK) goto cleanup
    SET(CURLOPT_URL, url);
    SET(CURLOPT_PROTOCOLS_STR, "https");
    SET(CURLOPT_PROXY, "");
    SET(CURLOPT_FOLLOWLOCATION, 0L);
    SET(CURLOPT_IPRESOLVE, CURL_IPRESOLVE_V4);
    SET(CURLOPT_OPENSOCKETFUNCTION, research_open);
    SET(CURLOPT_OPENSOCKETDATA, transfer);
    SET(CURLOPT_WRITEFUNCTION, research_write);
    SET(CURLOPT_WRITEDATA, transfer);
    SET(CURLOPT_NOPROGRESS, 0L);
    SET(CURLOPT_XFERINFOFUNCTION, research_progress);
    SET(CURLOPT_XFERINFODATA, transfer);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_TIMEOUT, 20L);
    SET(CURLOPT_CONNECTTIMEOUT, 8L);
    SET(CURLOPT_USERAGENT, "Synomancer/1.0 (macOS; user-requested research)");
    SET(CURLOPT_ACCEPT_ENCODING, "");
    #undef SET
    if (curl_easy_perform(client) != CURLE_OK) {
        result = transfer->blocked ? -2 : -1;
        goto cleanup;
    }
    if (curl_easy_getinfo(client, CURLINFO_RESPONSE_CODE, &result) != CURLE_OK || result != 200) goto cleanup;
    if (curl_easy_getinfo(client, CURLINFO_CONTENT_TYPE, &mime) != CURLE_OK || !mime) { result = -3; goto cleanup; }
    len = strcspn(mime, "; ");
    if (json) {
        if (len != 16 || strncasecmp(mime, "application/json", len)) result = -3;
    } else if (len == 9 && !strncasecmp(mime, "text/html", len)) {
        result = 200;
    } else if (len == 10 && !strncasecmp(mime, "text/plain", len)) {
        result = 1000;
    } else result = -3;
cleanup:
    curl_easy_cleanup(client);
    return result;
}
