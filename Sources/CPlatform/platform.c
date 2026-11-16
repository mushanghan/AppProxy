#include "CPlatform.h"
#include <libproc.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <unistd.h>
#include <signal.h>
#include <sys/wait.h>
int ap_process_ids(int32_t *ids, int bytes) { return proc_listallpids(ids, bytes); }
int ap_process_path(int32_t pid, char *buffer, uint32_t bytes) { return proc_pidpath(pid,buffer,bytes); }
int ap_available_port(void) {
 int fd=socket(AF_INET,SOCK_STREAM,0); if(fd<0) return -1;
 struct sockaddr_in addr={0}; addr.sin_len=sizeof(addr); addr.sin_family=AF_INET; addr.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
 if(bind(fd,(struct sockaddr*)&addr,sizeof(addr))!=0) {close(fd);return -1;}
 socklen_t n=sizeof(addr); if(getsockname(fd,(struct sockaddr*)&addr,&n)!=0) {close(fd);return -1;}
 int port=ntohs(addr.sin_port); close(fd); return port;
}
uint64_t ap_process_start_token(int32_t pid) {
 struct proc_bsdinfo info;
 if(proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,sizeof(info)) != sizeof(info)) return 0;
 return info.pbi_start_tvsec * 1000000ULL + info.pbi_start_tvusec;
}
int ap_suspend_child(int32_t pid) {
 struct proc_bsdinfo info;
 if (pid <= 1 || proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,sizeof(info)) != sizeof(info)
     || info.pbi_ppid != getpid() || kill(pid,SIGSTOP) != 0) return 0;
 for (int i=0; i<20; i++) {
   siginfo_t event={0};
   if (waitid(P_PID,(id_t)pid,&event,WSTOPPED|WNOHANG|WNOWAIT)==0
       && event.si_pid==pid && event.si_code==CLD_STOPPED) return 1;
   usleep(10000);
 }
 kill(pid,SIGCONT);
 return 0;
}
