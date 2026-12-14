unit module Scribe;

use Scribe::Config;
use Scribe::Core;
use Scribe::Server;
use Scribe::Migrations;
use Scribe::SchemaDiscovery;

sub open-scribe(
    Scribe::Config :$config = Scribe::Config.from-env-and-args(),
    :$schema-override,
    Int :$port,
    Str :$host,
    Bool :$create-db = False,
    --> Scribe::Server
) is export {
    try-create-db($config) if $create-db;
    my $core = Scribe::Core.new(:$config, :$schema-override);
    my $server = Scribe::Server.new(
        :$config,
        :$core,
        port => $port // $config.port,
        host => $host // $config.host,
    );
    return $server.start;
}
