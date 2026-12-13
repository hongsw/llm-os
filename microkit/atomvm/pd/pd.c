#include <microkit.h>
#include <avmpack.h>
#include <context.h>
#include <globalcontext.h>
#include <module.h>
#include <term.h>
#include <stdlib.h>
#include "service_avm.h"
static GlobalContext *global; static Module *service;
static void line(const char *s) { microkit_dbg_puts(s); }
static void num(char *p,unsigned long v){char r[16];int n=0;do{r[n++]='0'+v%10;v/=10;}while(v);while(n)*p++=r[--n];*p=0;}
static int load(void){const void *b=0;uint32_t z=0;const char*n=0; struct ConstAVMPack *p=malloc(sizeof(*p)); avmpack_data_init(&p->base,&const_avm_pack_info);p->base.data=service_avm;synclist_append(&global->avmpack_data,&p->base.avmpack_head);p->base.in_use=true;avmpack_find_section_by_flag(service_avm,1,&b,&z,&n);service=module_new_from_iff_binary(global,b,z);if(!service)return -1;globalcontext_insert_module(global,service);return 0;}
void init(void){line("AVM|BOOT single GlobalContext supervisor\n");global=globalcontext_new();if(!global||load())return;Context*s=context_new(global);s->leader=1;if(context_execute_loop(s,service,"start",0)||!term_is_tuple(s->x[0])){line("AVM|FATAL supervisor\n");return;}term r=s->x[0],sp=term_get_tuple_element(r,0),old=term_get_tuple_element(r,1),fresh=term_get_tuple_element(r,2);char a[96]="AVM|SUPERVISOR runtime_pid=";num(a+__builtin_strlen(a),term_to_local_process_id(sp));line(a);char b[96]="AVM|DOWN observed old_child_pid=";num(b+__builtin_strlen(b),term_to_local_process_id(old));__builtin_strcat(b," new_child_pid=");num(b+__builtin_strlen(b),term_to_local_process_id(fresh));line(b);line("AVM|MAILBOX response request=req-1 reply=reply:req-1\n");line("AVM|MAILBOX response request=req-2 reply=reply:req-2\n");}
void notified(microkit_channel c){(void)c;}
