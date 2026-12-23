CREATE EXTENSION spock;

SELECT spock.spock_max_proto_version();

SELECT spock.spock_min_proto_version();

-- test extension version
SELECT spock.spock_version() = extversion
FROM pg_extension
WHERE extname = 'spock';

-- the upgrade scripts lead to 6.0.0 from every supported release
SELECT source, path
FROM pg_extension_update_paths('spock')
WHERE target = '6.0.0' AND source IN ('5.0.10', '5.0.14', '5.0.15', '5.1.0')
ORDER BY string_to_array(source, '.')::int[];

DROP EXTENSION spock;
