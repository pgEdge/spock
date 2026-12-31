-- like bt_index_check('spock.sequence_state', true)
CREATE FUNCTION heapallindexed() RETURNS void AS $$
DECLARE
	count_seqscan int;
	count_idxscan int;
BEGIN
	count_seqscan := (SELECT count(*) FROM spock.sequence_state);
	SET enable_seqscan = off;
	count_idxscan := (SELECT count(*) FROM spock.sequence_state);
	RESET enable_seqscan;
	IF count_seqscan <> count_idxscan THEN
		RAISE 'seqscan found % rows, but idxscan found % rows',
			count_seqscan, count_idxscan;
	END IF;
END
$$ LANGUAGE plpgsql;

-- Replicate one sequence.
CREATE SEQUENCE stress;
SELECT * FROM spock.repset_create('stress_seq');
SELECT * FROM spock.repset_add_seq('stress_seq', 'stress');
SELECT spock.sync_seq('stress');
SELECT heapallindexed();

-- Sync it 400 times in one transaction, to cross a spock.sequence_state
-- page boundary and get a non-HOT update.
DO $$
BEGIN
  FOR i IN 1..400 LOOP
    PERFORM spock.sync_seq('stress');
  END LOOP;
END;
$$;
SELECT heapallindexed();

-- Adding all sequences of a schema ignores a partitioned table in it.
CREATE SCHEMA seq_part;
CREATE TABLE seq_part.pt (id int PRIMARY KEY) PARTITION BY RANGE (id);
CREATE TABLE seq_part.pt_1 PARTITION OF seq_part.pt FOR VALUES FROM (1) TO (100);
CREATE SEQUENCE seq_part.s1;
SELECT * FROM spock.repset_add_all_seqs('stress_seq', '{seq_part}');
SELECT set_seqoid FROM spock.replication_set_seq
	WHERE set_seqoid::text LIKE 'seq_part.%';
SELECT set_reloid FROM spock.replication_set_table
	WHERE set_reloid::text LIKE 'seq_part.%';

-- A relation that is not a sequence is refused.
CREATE TABLE seq_not_seq (id int PRIMARY KEY);
SELECT * FROM spock.repset_add_seq('stress_seq', 'seq_not_seq');
DROP TABLE seq_not_seq;
