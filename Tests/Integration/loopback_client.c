#include <curl/curl.h>
#include <string.h>
/* A separately compiled, same-named local fixture. Never modifies Apple binaries. */
int main(int argc,char **argv) {
 if(argc<2) return 2;
 CURL *c=curl_easy_init(); if(!c) return 2;
 for(int i=1;i+1<argc;i++) if(strcmp(argv[i],"--proxy")==0) curl_easy_setopt(c,CURLOPT_PROXY,argv[i+1]);
 curl_easy_setopt(c,CURLOPT_NOPROXY,""); curl_easy_setopt(c,CURLOPT_URL,argv[argc-1]);
 curl_easy_setopt(c,CURLOPT_TIMEOUT,5L);curl_easy_setopt(c,CURLOPT_FAILONERROR,1L);
 CURLcode r=curl_easy_perform(c);curl_easy_cleanup(c);return (int)r;
}
