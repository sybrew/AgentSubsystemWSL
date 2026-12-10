// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

extern char **environ;

static const char *real_path = "/usr/lib/agentswsl/git-real";

static const char *blocked[] =
	{ "commit", "merge", "rebase", "cherry-pick", "revert", "am", "push", NULL };

static int option_eats_next( const char *arg ) {

	if ( strchr( arg, '=' ) != NULL )
		return 0;

	return strcmp( arg, "-C" ) == 0 || strcmp( arg, "-c" ) == 0 || strcmp( arg, "--git-dir" ) == 0
		|| strcmp( arg, "--work-tree" ) == 0 || strcmp( arg, "--namespace" ) == 0
		|| strcmp( arg, "--super-prefix" ) == 0 || strcmp( arg, "--config-env" ) == 0
		|| strcmp( arg, "--exec-path" ) == 0;
}

static const char *subcommand( int argc, char **argv ) {

	int i;

	for ( i = 1; i < argc; i++ ) {
		const char *arg = argv[i];

		if ( strcmp( arg, "--" ) == 0 ) {
			if ( i + 1 < argc )
				return argv[i + 1];

			return NULL;
		}

		if ( arg[0] != '-' )
			return arg;

		if ( option_eats_next( arg ) )
			i++;
	}

	return NULL;
}

static int is_blocked( const char *name ) {

	int i;

	if ( name == NULL )
		return 0;

	for ( i = 0; blocked[i] != NULL; i++ )
		if ( strcmp( name, blocked[i] ) == 0 )
			return 1;

	return 0;
}

static int copy_to_memfd( void ) {

	int in;
	int out;
	char buf[65536];
	ssize_t n;
	in = open( real_path, O_RDONLY );

	if ( in < 0 )
		return -1;
	out = memfd_create( "git-real", MFD_CLOEXEC );

	if ( out < 0 ) {
		close( in );

		return -1;
	}

	while ( ( n = read( in, buf, sizeof buf ) ) > 0 ) {
		ssize_t off = 0;

		while ( off < n ) {
			ssize_t wrote = write( out, buf + off, (size_t)( n - off ) );

			if ( wrote < 0 ) {
				close( in );
				close( out );

				return -1;
			}
			off += wrote;
		}
	}
	close( in );

	if ( n < 0 ) {
		close( out );

		return -1;
	}

	if ( lseek( out, 0, SEEK_SET ) < 0 ) {
		close( out );

		return -1;
	}

	return out;
}

int main( int argc, char **argv ) {

	uid_t ruid      = getuid();
	gid_t rgid      = getgid();
	const char *sub = subcommand( argc, argv );
	int fd;

	if ( ruid != 0 && is_blocked( sub ) ) {
		fprintf( stderr, "git: '%s' is refused in the agents distro.\n", sub );

		return 1;
	}
	fd = copy_to_memfd();

	if ( fd < 0 ) {
		perror( "git" );

		return 127;
	}

	if ( ruid != 0 )
		if ( setgid( rgid ) != 0 || setuid( ruid ) != 0 ) {
			perror( "git" );

			return 127;
		}
	fexecve( fd, argv, environ );
	perror( "git" );

	return 127;
}
