class Build {
    method build($dist-path) {
        my $dir = $dist-path.IO.add('resources/libraries');
        $dir.mkdir;
        my $lib = $dir.add($*VM.platform-library-name('rjq'.IO).basename);
        my @cmd = %*ENV<CC> // 'cc', |<-O2 -Wall -shared -fPIC -o>, $lib.Str,
                  $dist-path.IO.add('src/rjq.c').Str;
        @cmd.push('-ldl') if $*KERNEL.name eq 'linux';
        say @cmd.join(' ');
        my $proc = run |@cmd;
        die "Could not compile src/rjq.c; is a C compiler installed?" if $proc.exitcode != 0;
        True
    }
}
