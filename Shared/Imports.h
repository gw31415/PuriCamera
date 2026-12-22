#include "PurismCore.h"
#include <Security/Security.h>
static inline void configurePeer(sec_protocol_options_t o,const uint8_t* key){
 dispatch_data_t data=dispatch_data_create(key,16,NULL,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
 dispatch_data_t iden=dispatch_data_create("Live2DCamera1",13,NULL,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
 sec_protocol_options_add_pre_shared_key(o,data,iden);
 sec_protocol_options_append_tls_ciphersuite(o,(tls_ciphersuite_t)0x00A8);
}
