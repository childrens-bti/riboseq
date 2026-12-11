//
// Subworkflow with functionality specific to the nf-core/riboseq pipeline
//

/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    IMPORT FUNCTIONS / MODULES / SUBWORKFLOWS
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/

include { UTILS_NFSCHEMA_PLUGIN     } from '../../nf-core/utils_nfschema_plugin'
include { paramsSummaryMap          } from 'plugin/nf-schema'
include { samplesheetToList         } from 'plugin/nf-schema'
include { paramsHelp                } from 'plugin/nf-schema'
include { completionEmail           } from '../../nf-core/utils_nfcore_pipeline'
include { completionSummary         } from '../../nf-core/utils_nfcore_pipeline'
include { UTILS_NFCORE_PIPELINE     } from '../../nf-core/utils_nfcore_pipeline'
include { UTILS_NEXTFLOW_PIPELINE   } from '../../nf-core/utils_nextflow_pipeline'

/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    SUBWORKFLOW TO INITIALISE PIPELINE
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/

workflow PIPELINE_INITIALISATION {

    take:
    version           // boolean: Display version and exit
    validate_params   // boolean: Boolean whether to validate parameters against the schema at runtime
    monochrome_logs   // boolean: Do not use coloured log outputs
    nextflow_cli_args //   array: List of positional nextflow CLI args
    outdir            //  string: The output directory where the results will be saved
    input             //  string: Path to input samplesheet
    help              // boolean: Display help message and exit
    help_full         // boolean: Show the full help message
    show_hidden       // boolean: Show hidden parameters in the help message

    main:

    ch_versions = channel.empty()

    //
    // Print version and exit if required and dump pipeline parameters to JSON file
    //
    UTILS_NEXTFLOW_PIPELINE (
        version,
        true,
        outdir,
        workflow.profile.tokenize(',').intersect(['conda', 'mamba']).size() >= 1
    )

    //
    // Validate parameters and generate parameter summary to stdout
    //

    def before_text = ""
    def after_text = ""
    before_text = """
-\033[2m----------------------------------------------------\033[0m-
                                        \033[0;32m,--.\033[0;30m/\033[0;32m,-.\033[0m
\033[0;34m        ___     __   __   __   ___     \033[0;32m/,-._.--~\'\033[0m
\033[0;34m  |\\ | |__  __ /  ` /  \\ |__) |__         \033[0;33m}  {\033[0m
\033[0;34m  | \\| |       \\__, \\__/ |  \\ |___     \033[0;32m\\`-._,-`-,\033[0m
                                        \033[0;32m`._,._,\'\033[0m
\033[0;35m  nf-core/riboseq ${workflow.manifest.version}\033[0m
-\033[2m----------------------------------------------------\033[0m-
"""
    after_text = """${workflow.manifest.doi ? "\n* The pipeline\n" : ""}${workflow.manifest.doi.tokenize(",").collect { doi -> "    https://doi.org/${doi.trim().replace('https://doi.org/','')}"}.join("\n")}${workflow.manifest.doi ? "\n" : ""}
* The nf-core framework
    https://doi.org/10.1038/s41587-020-0439-x

* Software dependencies
    https://github.com/nf-core/riboseq/blob/master/CITATIONS.md
"""
    if (monochrome_logs) {
        before_text = before_text.replaceAll(/\033\[[0-9;]*m/, '')
    }

    command = "nextflow run ${workflow.manifest.name} -profile <docker/singularity/.../institute> --input samplesheet.csv --outdir <OUTDIR>"

    UTILS_NFSCHEMA_PLUGIN (
        workflow,
        validate_params,
        null,
        help,
        help_full,
        show_hidden,
        before_text,
        after_text,
        command,
        false
    )

    //
    // Check config provided to the pipeline
    //
    UTILS_NFCORE_PIPELINE (
        nextflow_cli_args
    )

    //
    // Custom validation for pipeline parameters
    //
    validateInputParameters()

    //
    // Create channel from input file provided through params.input
    //

    channel
        .fromList(samplesheetToList(input, "${projectDir}/assets/schema_input.json"))
        .map {
            meta, fastq_1, fastq_2 ->
                if (!fastq_2) {
                    return [ meta.id, meta + [ single_end:true ], [ fastq_1 ] ]
                } else {
                    return [ meta.id, meta + [ single_end:false ], [ fastq_1, fastq_2 ] ]
                }
        }
        .groupTuple()
        .map { samplesheet ->
            validateInputSamplesheet(samplesheet, params.with_umi)
        }
        .map {
            meta, fastqs ->
                return [ meta, fastqs.flatten() ]
        }
        .set { ch_samplesheet }

    emit:
    samplesheet = ch_samplesheet
    versions    = ch_versions
}

/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    SUBWORKFLOW FOR PIPELINE COMPLETION
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/

workflow PIPELINE_COMPLETION {

    take:
    email           //  string: email address
    email_on_fail   //  string: email address sent on pipeline failure
    plaintext_email // boolean: Send plain-text email instead of HTML
    outdir          //    path: Path to output directory where results will be published
    monochrome_logs // boolean: Disable ANSI colour codes in log output
    multiqc_report  //  string: Path to MultiQC report

    main:
    summary_params = paramsSummaryMap(workflow, parameters_schema: "nextflow_schema.json")
    def multiqc_reports = multiqc_report.toList()
    def flat_export = params.flat_export

    //
    // Completion email and summary
    //
    workflow.onComplete {
        if (flat_export) {
            exportFlat(outdir)
        }

        if (email || email_on_fail) {
            completionEmail(
                summary_params,
                email,
                email_on_fail,
                plaintext_email,
                outdir,
                monochrome_logs,
                multiqc_reports.getVal(),
            )
        }

        completionSummary(monochrome_logs)
    }

    workflow.onError {
        log.error "Pipeline failed. Please refer to troubleshooting docs for common issues: https://nf-co.re/docs/running/troubleshooting"
    }
}

/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    FUNCTIONS
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/
//
// Link the files analysis uses into <outdir>/export/ (hard links, or copies where
// linking isn't possible), flat, each named
// <outdir name>_<tag><file name>. CAVATICA publishes only this folder
// (sb_nextflow_schema.yaml); see docs/output_policy.md. Runs only on success, and
// only with --flat_export; the nf-core layout in outdir is left unchanged.
//
def exportFlat(outdir) {
    if (!workflow.success) {
        return
    }
    // Where published files actually are depends on the platform. On CAVATICA a
    // relative outdir is published to <workDir>/../publish/<outdir> on the platform's
    // own file system, and only files there are collected; locally it is
    // <launchDir>/<outdir>. Every candidate is searched, and the export goes into the
    // one holding the most published files.
    def outStr   = outdir.toString()
    def relative = !outStr.contains('://') && !outStr.startsWith('/')
    def candidates = []
    if (relative) {
        candidates << workflow.workDir.parent.resolve('publish').resolve(outStr)
    }
    candidates << nextflow.file.FileHelper.toCanonicalPath(outStr)
    if (relative) {
        candidates << workflow.launchDir.resolve(outStr)
    }
    def report = []
    def counts = [:]   // existing candidate -> [path -> file]
    candidates.collect { c -> c.normalize() }.unique { c -> c.toUri().toString() }.each { c ->
        if (!java.nio.file.Files.isDirectory(c)) {
            report << "candidate ${c.toUri()}: not a directory"
            return
        }
        def found = [:]
        try {
            java.nio.file.Files.walk(c).withCloseable { stream ->
                stream.filter { p -> java.nio.file.Files.isRegularFile(p) }.forEach { p ->
                    def rel = c.relativize(p).toString()
                    if (!rel.startsWith('export/')) {
                        found[rel] = p
                    }
                }
            }
        } catch (Exception e) {
            report << "candidate ${c.toUri()}: listing failed: ${e}"
        }
        report << "candidate ${c.toUri()}: ${found.size()} files"
        counts[c] = found
    }
    if (counts.isEmpty() || counts.values().every { m -> m.isEmpty() }) {
        log.warn "Export skipped: no published files found.\n${report.join('\n')}"
        return
    }
    def root = counts.max { e -> e.value.size() }.key
    report << "export root: ${root.toUri()}"
    def prefix = root.fileName.toString()
    // Match globs against relative path strings with the default file system, so
    // matching also works when outdir is on a non-default file system.
    def fs     = java.nio.file.FileSystems.getDefault()
    // [glob relative to outdir, tag added after the prefix]. ORF-level TE rules come
    // before the gene-level one, which would otherwise also match orf_level/*.tsv.
    def rules = [
        ['alignment/star/sorted/*.sorted.cram',                 ''],
        ['alignment/star/sorted/*.sorted.cram.crai',            ''],
        // The genome FASTA (~3 GB) is not exported: its checksum is, and the run's params
        // JSON (pipeline_info/, not exported) records which FASTA was used. CRAMs also carry each sequence's MD5 (M5 tag),
        // so the standard reference decodes them.
        ['genome/cram_reference/genome.reference.sha256',       'cram_reference_'],
        // The transcriptome FASTA is built for this run (from the GTF, or --transcript_fasta), so it is exported in full.
        ['genome/cram_reference/transcriptome.*',               'cram_reference_'],
        ['multiqc/*/multiqc_report.html',                       ''],
        ['coverage/*.bigWig',                                   ''],
        ['psites/ribowaltz/ribowaltz_qc/*',                     ''],
        ['quantification/salmon/salmon.merged.*',               ''],
        ['quantification/inframe_psite/gene_counts.tsv',        'inframe_psite_'],
        ['quantification/orf_level/orf_psite_counts.tsv',       ''],
        ['orf_predictions/catalogue/**',                        ''],
        ['orf_predictions/ribotish_all/allsamples_*',           'ribotish_'],
        ['translational_efficiency/orf_level/*/*.{tsv,rds}',    'te_orf_'],
        ['translational_efficiency/orf_level/*.tsv',            'te_orf_'],
        ['translational_efficiency/*/*.{tsv,rds}',              'te_'],
        ['transcript_assembly/stringtie/stringtie_merge*.gtf',  ''],
    ]
    // relative path -> source file; files under the export root win over other copies
    def sources = [:]
    counts.each { c, found -> if (c != root) { sources.putAll(found) } }
    sources.putAll(counts[root])
    report << "files used from outside the export root: ${sources.keySet().count { rel -> !counts[root].containsKey(rel) }}"
    def files  = sources.keySet().collect { s -> fs.getPath(s) }
    def export = root.resolve('export')
    java.nio.file.Files.createDirectories(export)
    // Empty export/ first: a rerun into the same outdir (e.g. -resume) would otherwise
    // fail on existing names and keep files this run did not produce. Its files are
    // hard links or copies of published files, so the originals are kept.
    java.nio.file.Files.list(export).withCloseable { stream ->
        stream.filter { p -> java.nio.file.Files.isRegularFile(p) }.forEach { p -> java.nio.file.Files.delete(p) }
    }
    def failed = []
    def seen = [:]
    def done = [] as Set
    rules.each { rule ->
        def pattern = rule[0]
        def tag     = rule[1]
        def matcher = fs.getPathMatcher("glob:${pattern}")
        files.findAll { p -> matcher.matches(fs.getPath(p.toString())) && !done.contains(p) }.each { rel ->
            done << rel
            // TE files get their method folder in the name, e.g. te_anota2seq_, te_orf_dotseq_
            def depth  = tag == 'te_' ? 3 : 4
            def method = (tag.startsWith('te_') && rel.nameCount == depth) ? "${rel.getName(rel.nameCount - 2)}_" : ''
            def name   = "${prefix}_${tag}${method}${rel.fileName}"
            if (seen.containsKey(name)) {
                log.error "Export name collision: ${rel} and ${seen[name]} both map to ${name}; ${rel} not exported"
                return
            }
            seen[name] = rel
            def src = sources[rel.toString()]
            def dst = export.resolve(name)
            // One failed file is reported and the rest are still exported.
            try {
                // Hard links only work within one local file system; anything else
                // (e.g. CAVATICA's publish storage) goes through Nextflow's own copy.
                def local = java.nio.file.FileSystems.getDefault()
                def linked = false
                if (src.fileSystem == local && dst.fileSystem == local) {
                    try {
                        java.nio.file.Files.createLink(dst, src)
                        linked = true
                    } catch (UnsupportedOperationException | java.io.IOException | SecurityException _e) {
                        linked = false
                    }
                }
                if (!linked) {
                    nextflow.file.FileHelper.copyPath(src, dst)
                }
            } catch (Exception e) {
                failed << name
                log.error "Export of ${rel} as ${name} failed: ${e}"
            }
        }
    }
    if (seen.isEmpty()) {
        log.warn "Export found no files to export under ${root}"
    }
    def exported = seen.size() - failed.size()
    report << "exported ${exported} files to ${export.toUri()}"
    if (failed) {
        report << "failed to export ${failed.size()} files: ${failed.join(', ')}"
        log.error "Export incomplete: ${failed.size()} of ${seen.size()} files failed; see the errors above"
    }
    // Written into the export folder itself, so it is collected with the results and
    // shows where the export looked without needing the Nextflow log.
    try {
        java.nio.file.Files.write(export.resolve("${prefix}_export_report.txt"), (report.join('\n') + '\n').getBytes('UTF-8'))
    } catch (Exception e) {
        log.error "Could not write the export report: ${e}"
    }
    log.info "Exported ${exported} files to ${export}\n${report.join('\n')}"
}

//
// Check and validate pipeline parameters
//
def validateInputParameters() {
    genomeExistsError()
    removedParamsError()
    dotseqPrerequisitesError()
    kallistoPrerequisitesError()

    // Without a novel source, caller routing is a no-op; catalogue construction is independent.
    def novel_source_configured = !params.skip_stringtie || params.novel_gtf
    if (params.extended_orf_analysis && !novel_source_configured) {
        log.warn "--extended_orf_analysis is enabled but no novel-transcript source is configured (--skip_stringtie is true and --novel_gtf is unset). ORF callers will run against their usual annotation rather than a hybrid one; the ORF catalogue is still built."
    }
    if (params.extended_orf_analysis && params.skip_plastid) {
        log.warn "--extended_orf_analysis is enabled but --skip_plastid is true. ORF-level P-site quantification needs the plastid wiggle tracks and will be skipped; the ORF catalogue will still be built."
    }
    if (params.te_quantification_method == 'plastid_psite' && params.skip_plastid) {
        log.warn "--te_quantification_method plastid_psite requires plastid P-site tracks, but --skip_plastid is true. Gene-level TE falls back to the alignment-based (Salmon) count matrix instead. Set --skip_plastid false, or choose --te_quantification_method alignment or pseudo explicitly."
    }

    def enabled_caller_count = [
        !params.skip_ribotish, !params.skip_ribocode,
        params.run_ribotricer, params.run_rpbp, params.run_price,
    ].count(true)
    // With no caller there is no ORF table to catalogue, so nothing downstream runs.
    if (params.extended_orf_analysis && enabled_caller_count == 0) {
        log.warn "--extended_orf_analysis is enabled but every ORF caller is disabled. No ORF catalogue, ORF-level P-site quantification or ORF-level differential translation will be produced. Enable at least one of ribotish / ribocode / ribotricer / rpbp / price."
    }
    // A threshold above the enabled caller count yields a header-only consensus view.
    if (params.extended_orf_analysis && enabled_caller_count > 0 && params.orf_min_callers > enabled_caller_count) {
        log.warn "--orf_min_callers is ${params.orf_min_callers} but only ${enabled_caller_count} ORF caller(s) are enabled, so no ORF can reach the threshold and the consensus view will be empty. Lower --orf_min_callers or enable more callers."
    }

    // Without a novel source the ORF-DTE denominator is the primary Salmon matrix, keyed on
    // --gtf gene ids, while catalogue host genes also come from --canonical_gtf.
    if (params.extended_orf_analysis && enabled_caller_count > 0 && !novel_source_configured
        && params.canonical_gtf && !params.skip_plastid && params.contrasts) {
        log.warn "--canonical_gtf is supplied with no novel-transcript source, so ORF-level differential translation reuses the primary Salmon matrix, whose gene ids come from --gtf alone. Any ORF whose host gene exists only in --canonical_gtf has no row in that matrix and will be dropped from the ORF-level results; DTE_COUNTS_PREP reports the count on stderr. Set --skip_stringtie false or --novel_gtf to quantify the denominator against the full annotation instead."
    }
}

//
// Exit pipeline on removed parameters. Schema validation only warns about
// unrecognised parameters, too quiet for flags whose purpose was to suppress
// work the pipeline does regardless.
//
def removedParamsError() {
    def removed = [
        'min_mapped_reads'     : 'it was never applied to any sample',
        'skip_pseudo_alignment': 'pseudo-alignment is selected with --te_quantification_method and --pseudo_aligner',
        'skip_alignment'       : 'the pipeline has no index-only mode; every downstream stage needs the alignment',
    ]

    def supplied = removed.findAll { name, _reason -> params.containsKey(name) }
    if (supplied) {
        error("The following parameters have been removed:\n" + supplied.collect { name, reason -> "  --${name}: ${reason}" }.join('\n'))
    }
}

//
// Exit pipeline if kallisto is selected as the pseudo-aligner without what it
// needs: fragment length stats (single-end libraries) and a valid k-mer size.
//
def kallistoPrerequisitesError() {
    if (params.pseudo_aligner != 'kallisto' || params.te_quantification_method != 'pseudo') return

    if (!params.kallisto_quant_fraglen || !params.kallisto_quant_fraglen_sd) {
        error("--pseudo_aligner kallisto requires --kallisto_quant_fraglen and --kallisto_quant_fraglen_sd, which kallisto needs to quantify single-end libraries. Set both, or use --pseudo_aligner salmon.")
    }

    if (!params.kallisto_index && (params.pseudo_aligner_kmer_size % 2 == 0 || params.pseudo_aligner_kmer_size > 31)) {
        error("--pseudo_aligner_kmer_size ${params.pseudo_aligner_kmer_size} is invalid for kallisto index building: kallisto requires an odd k-mer size no greater than 31. Set --pseudo_aligner_kmer_size to an odd value <= 31, or supply a pre-built --kallisto_index.")
    }
}

//
// Exit pipeline if --translational_efficiency_method dotseq is selected
// without the ORF-level prerequisites that DOTSeq needs.
//
def dotseqPrerequisitesError() {
    if (!('dotseq' in params.translational_efficiency_method.tokenize(',')*.trim())) return

    def any_caller_enabled   = !params.skip_ribotish || !params.skip_ribocode || params.run_ribotricer || params.run_rpbp || params.run_price
    def orf_catalogue_active = params.extended_orf_analysis && any_caller_enabled

    if (!orf_catalogue_active || params.skip_plastid || !params.contrasts) {
        def missing = []
        if (!params.extended_orf_analysis) missing << "--extended_orf_analysis true"
        if (!any_caller_enabled)           missing << "at least one ORF caller (do not skip both ribocode and ribotish, or opt into ribotricer / rpbp / price)"
        if (params.skip_plastid)           missing << "--skip_plastid false"
        if (!params.contrasts)             missing << "--contrasts"
        error("--translational_efficiency_method dotseq runs only at the ORF level and requires: ${missing.join('; ')}. Pick anota2seq or deltate for the gene-level path, or wire up the ORF prerequisites.")
    }
}

//
// Validate channels from input samplesheet
//
def validateInputSamplesheet(input, default_with_umi) {
    def (metas, fastqs) = input[1..2]

    // Check that multiple runs of the same sample are of the same datatype i.e. single-end / paired-end
    def endedness_ok = metas.collect{ meta -> meta.single_end }.unique().size == 1
    if (!endedness_ok) {
        error("Please check input samplesheet -> Multiple runs of a sample must be of the same datatype i.e. single-end or paired-end: ${metas[0].id}")
    }

    def umi_status_ok = metas.collect { meta -> resolveSampleUmi(meta, default_with_umi) }.unique().size == 1
    if (!umi_status_ok) {
        error("Please check input samplesheet -> Multiple runs of a sample must have the same with_umi value: ${metas[0].id}")
    }

    // Trimming and alignment run once per sample after runs are merged, so all runs
    // need the same trim_args and star_args
    def sample_args = [:]
    ['trim_args', 'star_args'].each { key ->
        def values = metas.collect { meta -> resolveSampleArgs(meta, key) }.unique()
        if (values.size() != 1) {
            error("Please check input samplesheet -> Multiple runs of a sample must have the same ${key} value: ${metas[0].id}")
        }
        sample_args[key] = values[0]
    }

    // An empty value is dropped rather than kept as an empty value, so samples
    // without it keep the same meta (and cached tasks) as before the column existed.
    def clean_meta = metas[0].findAll { key, _value -> !(key in ['with_umi', 'trim_args', 'star_args']) }
    sample_args.each { key, value ->
        if (value) {
            clean_meta[key] = value
        }
    }
    return [ clean_meta, fastqs ]
}

// Per-sample extra tool arguments from a samplesheet column (trim_args, star_args); null when not set
def resolveSampleArgs(meta, key) {
    def value = meta[key]
    if (value instanceof List) {
        value = value ? value[0] : null
    }
    value = value?.toString()?.trim()
    return value ?: null
}

def resolveSampleUmi(meta, default_with_umi) {
    def sample_with_umi = meta.with_umi
    if (sample_with_umi instanceof List) {
        sample_with_umi = sample_with_umi ? sample_with_umi[0] : null
    }
    if (sample_with_umi == null || sample_with_umi == '') {
        sample_with_umi = default_with_umi
    }
    if (!(sample_with_umi instanceof Boolean)) {
        error("Please check input samplesheet -> with_umi must be true or false for sample: ${meta.id}")
    }
    return sample_with_umi
}

def samplesheetNeedsSalmonForStrandedness(input) {
    samplesheetToList(input, "${projectDir}/assets/schema_input.json")
        .any { meta, _fastq_1, _fastq_2 -> meta.strandedness == 'auto' }
}

//
// Get attribute from genome config file e.g. fasta
//
def getGenomeAttribute(attribute) {
    if (params.genomes && params.genome && params.genomes.containsKey(params.genome)) {
        if (params.genomes[ params.genome ].containsKey(attribute)) {
            return params.genomes[ params.genome ][ attribute ]
        }
    }
    return null
}

//
// Exit pipeline if incorrect --genome key provided
//
def genomeExistsError() {
    if (params.genomes && params.genome && !params.genomes.containsKey(params.genome)) {
        def error_string = "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~\n" +
            "  Genome '${params.genome}' not found in any config files provided to the pipeline.\n" +
            "  Currently, the available genome keys are:\n" +
            "  ${params.genomes.keySet().join(", ")}\n" +
            "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~"
        error(error_string)
    }
}
//
// Generate methods description for MultiQC
//
def toolCitationText() {
    // TODO nf-core: Optionally add in-text citation tools to this list.
    // Can use ternary operators to dynamically construct based conditions, e.g. params["run_xyz"] ? "Tool (Foo et al. 2023)" : "",
    // Uncomment function in methodsDescriptionText to render in MultiQC report
    def citation_text = [
            "Tools used in the workflow included:",
            "FastQC (Andrews 2010),",
            "MultiQC (Ewels et al. 2016)",
            "."
        ].join(' ').trim()

    return citation_text
}

def toolBibliographyText() {
    // TODO nf-core: Optionally add bibliographic entries to this list.
    // Can use ternary operators to dynamically construct based conditions, e.g. params["run_xyz"] ? "<li>Author (2023) Pub name, Journal, DOI</li>" : "",
    // Uncomment function in methodsDescriptionText to render in MultiQC report
    def reference_text = [
            "<li>Andrews S, (2010) FastQC, URL: https://www.bioinformatics.babraham.ac.uk/projects/fastqc/).</li>",
            "<li>Ewels, P., Magnusson, M., Lundin, S., & Käller, M. (2016). MultiQC: summarize analysis results for multiple tools and samples in a single report. Bioinformatics , 32(19), 3047–3048. doi: /10.1093/bioinformatics/btw354</li>"
        ].join(' ').trim()

    return reference_text
}

def methodsDescriptionText(mqc_methods_yaml) {
    // Convert  to a named map so can be used as with familiar NXF ${workflow} variable syntax in the MultiQC YML file
    def meta = [:]
    meta.workflow = workflow.toMap()
    meta["manifest_map"] = workflow.manifest.toMap()

    // Pipeline DOI
    if (meta.manifest_map.doi) {
        // Using a loop to handle multiple DOIs
        // Removing `https://doi.org/` to handle pipelines using DOIs vs DOI resolvers
        // Removing ` ` since the manifest.doi is a string and not a proper list
        def temp_doi_ref = ""
        def manifest_doi = meta.manifest_map.doi.tokenize(",")
        manifest_doi.each { doi_ref ->
            temp_doi_ref += "(doi: <a href=\'https://doi.org/${doi_ref.replace("https://doi.org/", "").replace(" ", "")}\'>${doi_ref.replace("https://doi.org/", "").replace(" ", "")}</a>), "
        }
        meta["doi_text"] = temp_doi_ref.substring(0, temp_doi_ref.length() - 2)
    } else meta["doi_text"] = ""
    meta["nodoi_text"] = meta.manifest_map.doi ? "" : "<li>If available, make sure to update the text to include the Zenodo DOI of version of the pipeline used. </li>"

    // Tool references
    meta["tool_citations"] = ""
    meta["tool_bibliography"] = ""

    // TODO nf-core: Only uncomment below if logic in toolCitationText/toolBibliographyText has been filled!
    // meta["tool_citations"] = toolCitationText().replaceAll(", \\.", ".").replaceAll("\\. \\.", ".").replaceAll(", \\.", ".")
    // meta["tool_bibliography"] = toolBibliographyText()


    def methods_text = mqc_methods_yaml.text

    def engine =  new groovy.text.SimpleTemplateEngine()
    def description_html = engine.createTemplate(methods_text).make(meta)

    return description_html.toString()
}

//
// Function to generate an error if contigs in genome fasta file > 512 Mbp
//
def checkMaxContigSize(fai_file) {
    def max_size = 512000000
    fai_file.eachLine { line ->
        def lspl  = line.split('\t')
        def chrom = lspl[0]
        def size  = lspl[1]
        if (size.toInteger() > max_size) {
            def error_string = "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~\n" +
                "  Contig longer than ${max_size}bp found in reference genome!\n\n" +
                "  ${chrom}: ${size}\n\n" +
                "  Provide the '--bam_csi_index' parameter to use a CSI instead of BAI index.\n\n" +
                "  Please see:\n" +
                "  https://github.com/nf-core/rnaseq/issues/744\n" +
                "~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~"
            error(error_string)
        }
    }
}
