#!/bin/bash
perl -e 'my $t=shift; alarm $t; exec @ARGV or die' "$@"
