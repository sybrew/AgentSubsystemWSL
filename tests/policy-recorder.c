/* Inert backend for the Linux policy tests. Reports the identity received by exec. */
#define _GNU_SOURCE
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main( int argc, char **argv ) {

	uid_t ruid, euid, suid;
	gid_t rgid, egid, sgid;
	int groups = getgroups( 0, NULL );

	/* Model a client starting a child through a second fixture entry point. */
	if ( argc >= 3 && strcmp( argv[1], "reenter-fixture" ) == 0 ) {
		execv( FIXTURE_CHILD, &argv[1] );
		perror( "fixture child" );

		return 2;
	}

	if ( getresuid( &ruid, &euid, &suid ) || getresgid( &rgid, &egid, &sgid ) || groups < 0 )
		return 1;
	printf( "%u %u %u %u %u %u %d\n", ruid, euid, suid, rgid, egid, sgid, groups );

	for ( int i = 0; i < argc; ++i )
		puts( argv[i] );

	return 0;
}
