process BAM_TO_CRAM {
    tag "${meta.id}"
    label 'process_medium'

    container "${workflow.containerEngine in ['singularity', 'apptainer'] && !task.ext.singularity_pull_docker_container
        ? 'https://community-cr-prod.seqera.io/docker/registry/v2/blobs/sha256/8c/8c5d2818c8b9f58e1fba77ce219fdaf32087ae53e857c4a496402978af26e78c/data'
        : 'community.wave.seqera.io/library/htslib_samtools:1.23.1--5b6bb4ede7e612e5'}"

    input:
    tuple val(meta), path(bam)
    tuple path(fasta), path(fai)

    output:
    tuple val(meta), path("${prefix}.cram"), path("${prefix}.cram.crai"), emit: cram
    tuple val("${task.process}"), val('samtools'), eval('samtools version | sed "1!d;s/.* //"'), emit: versions_samtools, topic: versions

    when:
    task.ext.when == null || task.ext.when

    script:
    prefix = task.ext.prefix ?: "${meta.id}.sorted"
    """
    samtools quickcheck -v ${bam}
    # Every @SQ in the BAM must be in the reference with the same length, or the CRAM
    # cannot be written or read back (e.g. a --transcript_fasta whose transcripts differ
    # from the GTF STAR aligned to).
    samtools view -H ${bam} | awk -F'\\t' '\$1 == "@SQ" { for (i = 2; i <= NF; i++) { if (\$i ~ /^SN:/) sn = substr(\$i, 4); if (\$i ~ /^LN:/) len = substr(\$i, 4) } print sn "\\t" len }' | sort > ${prefix}.bam.sq
    cut -f1,2 ${fai} | sort > ${prefix}.ref.sq
    if [ -n "\$(comm -23 ${prefix}.bam.sq ${prefix}.ref.sq | head -1)" ]; then
        echo "ERROR: ${bam} has sequences missing from ${fasta}, or with different lengths:" >&2
        comm -23 ${prefix}.bam.sq ${prefix}.ref.sq | head -5 >&2
        exit 1
    fi
    samtools view --no-PG -C -T ${fasta} --threads ${task.cpus - 1} -o ${prefix}.cram ${bam}
    samtools index -@ ${task.cpus - 1} ${prefix}.cram ${prefix}.cram.crai
    samtools quickcheck -v ${prefix}.cram

    # Compare read counts by flag between the BAM and the CRAM. Decoding the whole
    # CRAM also checks that it reads back with this reference.
    samtools flagstat -@ ${task.cpus - 1} -O tsv ${bam} > ${prefix}.bam.flagstat.tsv
    samtools flagstat -@ ${task.cpus - 1} -O tsv --input-fmt-option reference=${fasta} ${prefix}.cram > ${prefix}.cram.flagstat.tsv
    if ! cmp -s ${prefix}.bam.flagstat.tsv ${prefix}.cram.flagstat.tsv; then
        echo "ERROR: read counts differ between ${bam} and ${prefix}.cram" >&2
        diff ${prefix}.bam.flagstat.tsv ${prefix}.cram.flagstat.tsv >&2
        exit 1
    fi
    """

    stub:
    prefix = task.ext.prefix ?: "${meta.id}.sorted"
    """
    touch ${prefix}.cram ${prefix}.cram.crai
    """
}
