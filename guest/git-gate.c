// SPDX-FileCopyrightText: 2026 Sybre Waaijer, CyberWire B.V.
// SPDX-License-Identifier: MIT

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

extern char **environ;

static const char *real_path = "/usr/lib/agentswsl/git-real";

static const char *blocked[] =
	{ "commit", "merge", "rebase", "cherry-pick", "revert", "am", "push", NULL };

static int option_eats_next( const char *arg ) {

	return strcmp( arg, "-C" ) == 0 || strcmp( arg, "-c" ) == 0 || strcmp( arg, "--git-dir" ) == 0
		|| strcmp( arg, "--work-tree" ) == 0 || strcmp( arg, "--namespace" ) == 0
		|| strcmp( arg, "--attr-source" ) == 0 || strcmp( arg, "--config-env" ) == 0
		|| strcmp( arg, "--shallow-file" ) == 0;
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

		if ( strcmp( arg, "--exec-path" ) == 0 || strcmp( arg, "--version" ) == 0
			|| strcmp( arg, "-v" ) == 0 || strcmp( arg, "--help" ) == 0 || strcmp( arg, "-h" ) == 0 ) {
			return NULL;
		}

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

/* A single-user namespace can map the caller but leave the system owner
 * unmapped. Never treat a particular numeric overflow UID as root. */
static int single_user_namespace( uid_t caller ) {

	unsigned int inside, outside, count;
	char extra;
	FILE *map = fopen( "/proc/self/uid_map", "re" );
	int fields;

	if ( !map )
		return 0;

	fields = fscanf( map, "%u %u %u %c", &inside, &outside, &count, &extra );
	fclose( map );

	return fields == 3 && inside == caller && count == 1;
}

static int trusted_owner( const struct stat *package ) {

	struct stat system, wrapper, store;
	uid_t caller = getuid();

	if ( package->st_uid == 0 )
		return 1;

	/* In a restricted namespace only, require the same protected system
	 * owner as the wrapper, /usr and the package directory. The caller
	 * cannot own any of them or acquire privileges from the executable. */
	if ( !caller || package->st_uid == caller || prctl( PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0 ) != 1
		|| !single_user_namespace( caller ) || lstat( "/usr", &system ) != 0
		|| stat( "/proc/self/exe", &wrapper ) != 0 || lstat( "/usr/lib/agentswsl", &store ) != 0 )
		return 0;

	return S_ISDIR( system.st_mode ) && S_ISREG( wrapper.st_mode ) && S_ISDIR( store.st_mode )
		&& package->st_uid == system.st_uid && package->st_uid == wrapper.st_uid
		&& package->st_uid == store.st_uid && package->st_dev == store.st_dev
		&& ( ( system.st_mode | wrapper.st_mode | store.st_mode ) & ( S_IWGRP | S_IWOTH ) ) == 0;
}

static int open_package( void ) {

	struct stat info;
	int fd = open( real_path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC );

	if ( fd < 0 )
		return -1;

	/* Inspect the same inode we execute. A package replacement cannot race a pathname check. */
	if ( fstat( fd, &info ) == 0 && S_ISREG( info.st_mode ) && trusted_owner( &info )
		&& ( info.st_mode & ( S_ISUID | S_ISGID | S_IWGRP | S_IWOTH ) ) == 0
		&& fgetxattr( fd, "security.capability", NULL, 0 ) < 0
		&& ( errno == ENODATA || errno == ENOTSUP ) ) {
		return fd;
	}

	close( fd );
	errno = EACCES;

	return -1;
}

int main( int argc, char **argv ) {

	uid_t ruid = getuid();
	char *name;
	int dashed;
	int transport;
	const char *sub;
	int fd;

	if ( argc < 1 || argv[0] == NULL || geteuid() != ruid || getegid() != getgid() ) {
		fputs( "git: invalid command wrapper installation or invocation.\n", stderr );

		return 126;
	}

	name      = strrchr( argv[0], '/' );
	name      = name ? name + 1 : argv[0];
	dashed    = strncmp( name, "git-", 4 ) == 0;
	sub       = dashed ? name + 4 : subcommand( argc, argv );
	transport = dashed && ( strcmp( sub, "send-pack" ) == 0 || strcmp( sub, "receive-pack" ) == 0 );

	/* Package helpers invoke Git built-ins by name. Apply the same decision to that verb. */
	if ( ruid != 0 && ( is_blocked( sub ) || transport ) ) {
		fprintf( stderr, "AgentSubSystem: '%s' is refused because the operator enabled Restrict Git commands.\n"
			"Skip this operation and report what is ready for review. Do not retry through a script or another tool.\n", sub );

		return 1;
	}

	/* A status check can otherwise refresh the on-disk index, even on a read-only share. */
	if ( ruid != 0 && sub && strcmp( sub, "status" ) == 0 && setenv( "GIT_OPTIONAL_LOCKS", "0", 1 ) != 0 ) {
		perror( "AgentSubSystem: cannot disable optional Git locks" );

		return 126;
	}

	/* Use the caller's existing credentials throughout, including under no_new_privs. */
	fd = open_package();

	if ( fd < 0 ) {
		perror( "AgentSubSystem: cannot open the installed Git package" );

		return 127;
	}

	argv[0] = dashed ? name : "git";
	fexecve( fd, argv, environ );
	perror( "AgentSubSystem: cannot start the installed Git package" );

	return 127;
}
