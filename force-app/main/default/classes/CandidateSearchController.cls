/**
 * CandidateSearchController
 *
 * @AuraEnabled facade for Candidate Search (spec section 6.1). Lists and nested objects go in and out as JSON
 * strings (Lightning Web Security delivered typed object lists to Apex as blank objects).
 *
 * Each call does at most one prompt call or one TK search, so the UI can render in between
 * (parse, then search; search, then explain). Job match is the exception allowed by the spec: searchWithUrl,
 * then one search with the Apex-refined parts when the refinement changed them.
 *
 * Errors reach the LWC as AuraHandledException with a readable message. A Textkernel failure on runSearch is
 * returned in the response's "error" instead of thrown, so the failed search can still be audited.
 *
 * All of spec 6.1: parseQuery, startJobMatch, runSearch, refine, explainResults, autocompleteSkills,
 * getRecentAndSaved, saveSearch, setFavourite, logAction, getCompareData, bulkAddToJob, bulkAddToTalentPool.
 * Added for the candidate panel: getCandidateDetail.
 */
public with sharing class CandidateSearchController {

    // ═════════════════════════════════════════════════════════════
    // Natural language
    // ═════════════════════════════════════════════════════════════

    /**
     * NL text to criteria JSON. On an AI failure the search still works without AI: the text becomes one keyword
     * chip and trace.aiError says why.
     */
    @AuraEnabled
    public static String parseQuery(String text, String lang) {
        CsI18n.use(lang);
        if (String.isBlank(text)) throw fail('Type what you are looking for first.');
        Map<String, Object> trace = new Map<String, Object>{
            'searchType' => 'Natural language',
            'naturalLanguage' => text.trim(),
            'promptTemplate' => SearchAiService.PARSE_PROMPT
        };
        Map<String, Object> criteria;
        try {
            SearchAiService.ParseOutcome out = SearchAiService.parse(text);
            criteria = out.criteria;
            putUsage(trace, out.usage);
        } catch (Exception e) {
            criteria = CriteriaService.newCriteria('nl');
            criteria.put('naturalLanguage', text.trim().abbreviate(255));
            CriteriaService.items(criteria).add(new Map<String, Object>{
                'id' => 'c1', 'kind' => 'keyword', 'label' => text.trim().abbreviate(CriteriaService.MAX_LABEL),
                'value' => text.trim(), 'weight' => 'required', 'origin' => 'nl'
            });
            trace.put('aiError', CsI18n.t('aiParseFailed', new List<Object>{ e.getMessage() }));
        }
        criteria.put('trace', trace);
        return CriteriaService.serialize(criteria);
    }

    // ═════════════════════════════════════════════════════════════
    // Search
    // ═════════════════════════════════════════════════════════════

    /** Runs the criteria. auditId null = page 1 (new audit); otherwise appends the page at offset to that audit. */
    @AuraEnabled
    public static String runSearch(String criteriaJson, Integer offset, Id auditId, String lang) {
        CsI18n.use(lang);
        Map<String, Object> criteria;
        Map<String, Object> trace;
        try {
            criteria = CriteriaService.parse(criteriaJson);
            trace = CriteriaService.stripTrace(criteria);
            CriteriaService.validate(criteria);
        } catch (CriteriaService.CriteriaException e) {
            throw fail(e.getMessage());
        }

        CriteriaService.BuildResult built = CriteriaService.toQueryParts(criteria);
        if (built.isEmpty()) throw fail('None of the criteria can be sent to Textkernel yet. Add a title, skill or keyword.');

        TkSearchClient.SearchOptions opts = built.options();
        opts.offset = offset == null ? 0 : offset;
        SearchRun run = new SearchRun();
        run.criteria = criteria;
        run.trace = trace;
        run.criteriaIds = built.criteriaIds;
        run.queryCriteriaIds = built.queryCriteriaIds;
        run.excludedCriteriaIds = built.excludedCriteriaIds;
        run.notices.addAll(built.notices);
        run.auditId = auditId;
        if (trace.get('aiError') != null) run.notices.add(String.valueOf(trace.get('aiError')));

        try {
            run.result = TkSearchClient.search(built.parts, opts);
        } catch (TkSearchClient.TkException e) {
            return searchFailed(run, e.getMessage());
        }
        return finish(run);
    }

    /**
     * Job match (spec 3b): searchWithUrl on the indexed job document, chips from the generated parts, Apex
     * refinement, and a second search only when the refinement changed the parts. Falls back to criteria built
     * from the job record when the job is not indexed or the doc:// URL is wrong.
     */
    @AuraEnabled
    public static String startJobMatch(Id jobId, String lang) {
        CsI18n.use(lang);
        if (jobId == null) throw fail('No job was given.');
        SObject job;
        try {
            job = CriteriaService.loadJob(jobId);
        } catch (Exception e) {
            throw fail(e.getMessage());
        }
        String jobLabel = jobName(job);

        SearchRun run = new SearchRun();
        run.trace = new Map<String, Object>{ 'searchType' => 'Job match' };
        String docUrl = TkSearchClient.jobDocUrl(jobId);
        String indexError;

        try {
            TkSearchClient.Result indexed = TkSearchClient.searchWithUrl(docUrl, null);
            if (indexed.queryParts.isEmpty()) {
                indexError = 'Textkernel did not return the generated query';
            } else {
                Map<String, Object> criteria = CriteriaService.newCriteria('job');
                criteria.put('jobId', jobId);
                criteria.put('tkJobDocId', TkSearchClient.jobDocId(jobId));
                criteria.put('items', CriteriaService.fromTkQueryParts(indexed.queryParts));
                run.criteria = criteria;

                Boolean changed = CriteriaService.refineFromJob(criteria, job);
                CriteriaService.BuildResult built = CriteriaService.toQueryParts(criteria);
                run.notices.addAll(built.notices);
                run.notices.add(CsI18n.t('jobDocNotice', new List<Object>{ jobLabel }));
                if (changed) {
                    run.notices.add(CsI18n.t('adjustedQuery'));
                    run.criteriaIds = built.criteriaIds;
                    run.queryCriteriaIds = built.queryCriteriaIds;
        run.excludedCriteriaIds = built.excludedCriteriaIds;
                    try {
                        run.result = TkSearchClient.search(built.parts, built.options());
                    } catch (TkSearchClient.TkException e) {
                        // The indexed result is still good: show it rather than fail the match
                        run.notices.add(CsI18n.t('adjustedFailed', new List<Object>{ e.getMessage() }));
                        run.result = indexed;
                        run.criteriaIds = idsInOrder(criteria);
                        run.queryCriteriaIds = new List<String>();
                        run.excludedCriteriaIds = new List<String>();
                    }
                    if (run.result !== indexed) {
                        run.result.requestXml = indexed.requestXml + '\n\n' + run.result.requestXml;
                    }
                } else {
                    run.result = indexed;
                    run.criteriaIds = idsInOrder(criteria);
                }
            }
        } catch (TkSearchClient.TkException e) {
            indexError = e.getMessage();
        }

        if (run.result == null) {
            try {
                run.criteria = CriteriaService.fromJobRecord(job);
                run.criteria.put('tkJobDocId', null);
                CriteriaService.validate(run.criteria);
            } catch (CriteriaService.CriteriaException e) {
                throw fail('This job is not in the Textkernel index (' + indexError + ') and ' + e.getMessage());
            }
            CriteriaService.BuildResult built = CriteriaService.toQueryParts(run.criteria);
            run.criteriaIds = built.criteriaIds;
            run.queryCriteriaIds = built.queryCriteriaIds;
        run.excludedCriteriaIds = built.excludedCriteriaIds;
            run.notices.addAll(built.notices);
            run.notices.add(CsI18n.t('jobDocFallback', new List<Object>{ indexError, jobLabel }));
            try {
                run.result = TkSearchClient.search(built.parts, built.options());
            } catch (TkSearchClient.TkException e) {
                return searchFailed(run, e.getMessage());
            }
        }
        run.recentName = 'Match: ' + jobLabel;
        return finish(run);
    }

    // ═════════════════════════════════════════════════════════════
    // Refine (chat)
    // ═════════════════════════════════════════════════════════════

    /**
     * One chat turn. Returns { criteria, reply, needsClarification, patch, diff }. When the patch is empty
     * (a question, or a clarification) the LWC does not re-run the search. The returned criteria carry a trace
     * so the next runSearch is audited as a Refine with this audit as its parent.
     */
    @AuraEnabled
    public static String refine(String criteriaJson, String message, String historyJson, Id auditId, String lang) {
        CsI18n.use(lang);
        Map<String, Object> criteria;
        try {
            criteria = CriteriaService.parse(criteriaJson);
            CriteriaService.stripTrace(criteria);
        } catch (CriteriaService.CriteriaException e) {
            throw fail(e.getMessage());
        }

        SearchAiService.RefineOutcome out;
        try {
            out = SearchAiService.refine(criteria, message, historyJson, resultSummary(auditId));
        } catch (Exception e) {
            throw fail('The assistant could not apply that: ' + e.getMessage() + ' You can still edit the chips directly.');
        }

        Map<String, Object> trace = new Map<String, Object>{
            'searchType' => 'Refine',
            'parentAuditId' => auditId,
            'naturalLanguage' => message,
            'aiReply' => out.reply,
            'promptTemplate' => SearchAiService.REFINE_PROMPT
        };
        putUsage(trace, out.usage);
        out.criteria.put('trace', trace);

        return System.JSON.serialize(new Map<String, Object>{
            'criteria' => out.criteria,
            'reply' => out.reply,
            'needsClarification' => out.needsClarification,
            'patch' => out.patch,
            'diff' => out.diff
        });
    }

    /** Top 10 rows of the current audit, for questions about the results. */
    @TestVisible
    private static String resultSummary(Id auditId) {
        if (auditId == null) return '[]';
        List<Object> out = new List<Object>();
        for (Search_Audit_Result__c r : [
            SELECT TK_Doc_Id__c, Rank__c, TK_Score_Pct__c, TK_Query_Part_Scores__c, TK_Criteria_Map__c,
                   Pipeline_Flags__c, AI_Explanation__c, Contact__r.Name, Contact__r.Title, Contact__r.MailingCity
            FROM Search_Audit_Result__c
            WHERE Search_Audit__c = :auditId AND Hidden_By_Exclusion__c = false
            ORDER BY Rank__c ASC LIMIT 10
        ]) {
            Map<String, List<String>> m = SearchAuditService.metAndNotMet(r.TK_Query_Part_Scores__c, r.TK_Criteria_Map__c);
            out.add(new Map<String, Object>{
                'rank' => r.Rank__c,
                'name' => r.Contact__r == null ? null : r.Contact__r.Name,
                'title' => r.Contact__r == null ? null : r.Contact__r.Title,
                'city' => r.Contact__r == null ? null : r.Contact__r.MailingCity,
                'score' => r.TK_Score_Pct__c,
                'met' => m.get('met'),
                'notMet' => m.get('notMet'),
                'pipeline' => r.Pipeline_Flags__c,
                'explanation' => r.AI_Explanation__c
            });
        }
        return System.JSON.serialize(out);
    }

    // ═════════════════════════════════════════════════════════════
    // Explain
    // ═════════════════════════════════════════════════════════════

    /** Explains up to Explain_Batch_Size__c candidates of an audit. Returns [{docId, summary, criteria[]}]. */
    @AuraEnabled
    public static String explainResults(Id auditId, String docIdsJson, String lang) {
        CsI18n.use(lang);
        if (auditId == null) throw fail('Run the search before asking for explanations.');
        List<String> docIds;
        try {
            docIds = (List<String>) System.JSON.deserialize(String.isBlank(docIdsJson) ? '[]' : docIdsJson, List<String>.class);
        } catch (Exception e) {
            throw fail('docIdsJson must be a JSON list of doc ids.');
        }
        Integer batch = CandidateSearchConfig.get().explainBatchSize;
        if (docIds.size() > batch) {
            List<String> first = new List<String>();
            for (Integer i = 0; i < batch; i++) first.add(docIds[i]);
            docIds = first;
        }
        if (docIds.isEmpty()) return '[]';

        List<Search_Audit__c> audits = [SELECT Id, Criteria_JSON__c FROM Search_Audit__c WHERE Id = :auditId LIMIT 1];
        if (audits.isEmpty()) throw fail('That search is no longer available.');
        Map<String, Object> criteria = CriteriaService.parse(audits[0].Criteria_JSON__c);

        List<SearchAiService.ExplainCandidate> candidates = explainInput(auditId, docIds);
        if (candidates.isEmpty()) {
            throw fail('Those results are still being saved. Try Explain again in a moment.');
        }

        SearchAiService.ExplainOutcome out;
        try {
            out = SearchAiService.explain(criteria, candidates);
        } catch (Exception e) {
            // Thrown, so nothing is written here (it would be rolled back); the LWC shows the message on the rows
            throw fail('Explanations are not available right now: ' + e.getMessage());
        }
        SearchAuditService.recordExplanations(auditId, out.explanations, out.usage);
        return System.JSON.serialize(out.explanations);
    }

    /** Only the fields the explain prompt needs (data governance, section 7.0). */
    @TestVisible
    private static List<SearchAiService.ExplainCandidate> explainInput(Id auditId, List<String> docIds) {
        Set<String> keys = new Set<String>();
        for (String d : docIds) keys.add(SearchAuditService.key(auditId, d));
        List<Search_Audit_Result__c> rows = [
            SELECT TK_Doc_Id__c, Contact__c, TK_Score_Pct__c, TK_Query_Part_Scores__c, TK_Criteria_Map__c, TK_Result_XML__c,
                   Contact__r.Title, Contact__r.MailingCity
            FROM Search_Audit_Result__c
            WHERE Audit_Doc_Key__c IN :keys AND TK_Criteria_Map__c != null
            ORDER BY Rank__c ASC
        ];

        Set<Id> contactIds = new Set<Id>();
        for (Search_Audit_Result__c r : rows) if (r.Contact__c != null) contactIds.add(r.Contact__c);
        Map<Id, List<String>> skills = skillsFor(contactIds);
        Map<Id, List<String>> notes = notesFor(contactIds);

        List<SearchAiService.ExplainCandidate> out = new List<SearchAiService.ExplainCandidate>();
        for (Search_Audit_Result__c r : rows) {
            SearchAiService.ExplainCandidate c = new SearchAiService.ExplainCandidate();
            c.docId = r.TK_Doc_Id__c;
            c.score = r.TK_Score_Pct__c;
            Map<String, List<String>> m = SearchAuditService.metAndNotMet(r.TK_Query_Part_Scores__c, r.TK_Criteria_Map__c);
            c.met = m.get('met');
            c.notMet = m.get('notMet');
            TkSearchClient.Hit h = TkSearchClient.parseHitXml(r.TK_Result_XML__c);
            for (List<String> snippets : h.highlights.values()) {
                for (String s : snippets) {
                    if (c.highlights.size() < 8) c.highlights.add(s.stripHtmlTags().abbreviate(300));
                }
            }
            c.profile.put('title', r.Contact__r == null ? null : r.Contact__r.Title);
            c.profile.put('city', r.Contact__r == null ? null : r.Contact__r.MailingCity);
            c.profile.put('skills', r.Contact__c == null || !skills.containsKey(r.Contact__c) ? new List<String>() : skills.get(r.Contact__c));
            c.profile.put('recentNotes', r.Contact__c == null || !notes.containsKey(r.Contact__c) ? new List<String>() : notes.get(r.Contact__c));
            out.add(c);
        }
        return out;
    }

    private static Map<Id, List<String>> skillsFor(Set<Id> contactIds) {
        Map<Id, List<String>> out = new Map<Id, List<String>>();
        if (contactIds.isEmpty()) return out;
        try {
            for (TR1__Skills__c s : [
                SELECT TR1__Contact__c, TR1__Master_Skill_Name__c FROM TR1__Skills__c
                WHERE TR1__Contact__c IN :contactIds AND TR1__Master_Skill_Name__c != null
                ORDER BY TR1__Master_Skill_Name__c LIMIT 500
            ]) {
                if (!out.containsKey(s.TR1__Contact__c)) out.put(s.TR1__Contact__c, new List<String>());
                if (out.get(s.TR1__Contact__c).size() < 20) out.get(s.TR1__Contact__c).add(s.TR1__Master_Skill_Name__c);
            }
        } catch (Exception e) {
            System.debug(LoggingLevel.WARN, 'Skills not loaded: ' + e.getMessage());
        }
        return out;
    }

    /** The 3 latest task notes per candidate, with source and date so evidence can cite them. */
    private static Map<Id, List<String>> notesFor(Set<Id> contactIds) {
        Map<Id, List<String>> out = new Map<Id, List<String>>();
        if (contactIds.isEmpty()) return out;
        for (Task t : [
            SELECT WhoId, Subject, Description, ActivityDate, CreatedDate FROM Task
            WHERE WhoId IN :contactIds
            ORDER BY CreatedDate DESC LIMIT 200
        ]) {
            // Description is a long text field, so it cannot be filtered in SOQL: skip blank notes here
            if (String.isBlank(t.Description)) continue;
            if (!out.containsKey(t.WhoId)) out.put(t.WhoId, new List<String>());
            List<String> l = out.get(t.WhoId);
            if (l.size() >= 3) continue;
            Date d = t.ActivityDate != null ? t.ActivityDate : t.CreatedDate.date();
            l.add('[' + (t.Subject == null ? 'Task' : t.Subject.abbreviate(60)) + ', ' + String.valueOf(d) + '] ' + t.Description.abbreviate(400));
        }
        return out;
    }

    // ═════════════════════════════════════════════════════════════
    // Skills autocomplete, recent and saved searches, actions
    // ═════════════════════════════════════════════════════════════

    @AuraEnabled(cacheable=true)
    public static String autocompleteSkills(String prefix, String lang) {
        CsI18n.use(lang);
        if (String.isBlank(prefix) || prefix.trim().length() < 2) return '[]';
        try {
            return System.JSON.serialize(TkSkillsClient.autocomplete(prefix, null, 10));
        } catch (Exception e) {
            throw fail(e.getMessage());
        }
    }

    /** Type-ahead: Textkernel professions (job titles) for the typed text. Returns [{ codeId, description }]. */
    @AuraEnabled
    public static String suggestProfessions(String prefix, String lang) {
        CsI18n.use(lang);
        if (String.isBlank(prefix) || prefix.trim().length() < 2) return '[]';
        try {
            return System.JSON.serialize(TkSkillsClient.autocompleteProfessions(prefix, 5));
        } catch (Exception e) {
            throw fail(e.getMessage());
        }
    }

    /** Names for Textkernel skill codes (KS ids, JSON list), for the Profile tab. Cacheable per Textkernel's terms. */
    @AuraEnabled(cacheable=true)
    public static String describeSkills(String skillIdsJson, String lang) {
        CsI18n.use(lang);
        List<String> ids;
        try {
            ids = (List<String>) System.JSON.deserialize(String.isBlank(skillIdsJson) ? '[]' : skillIdsJson, List<String>.class);
        } catch (Exception e) {
            throw fail('skillIdsJson must be a JSON list of skill ids.');
        }
        try {
            return System.JSON.serialize(TkSkillsClient.lookupSkills(ids));
        } catch (Exception e) {
            throw fail(e.getMessage());
        }
    }

    /** Skills and certifications Textkernel associates with a profession. Returns [{ id, description, score }]. */
    @AuraEnabled
    public static String suggestSkillsForProfession(Integer professionCodeId, String lang) {
        CsI18n.use(lang);
        if (professionCodeId == null) return '[]';
        try {
            return System.JSON.serialize(TkSkillsClient.suggestSkillsFromProfessions(new List<Integer>{ professionCodeId }, 12));
        } catch (Exception e) {
            throw fail(e.getMessage());
        }
    }

    /** Skills related to the given skill codes (KS ids, JSON list). Returns [{ id, description, score }]. */
    @AuraEnabled
    public static String suggestSimilarSkills(String skillIdsJson, String lang) {
        CsI18n.use(lang);
        List<String> ids;
        try {
            ids = (List<String>) System.JSON.deserialize(String.isBlank(skillIdsJson) ? '[]' : skillIdsJson, List<String>.class);
        } catch (Exception e) {
            throw fail('skillIdsJson must be a JSON list of skill ids.');
        }
        if (ids.isEmpty()) return '[]';
        try {
            return System.JSON.serialize(TkSkillsClient.suggestSkillsFromSkills(ids, 12));
        } catch (Exception e) {
            throw fail(e.getMessage());
        }
    }

    @AuraEnabled
    public static String getRecentAndSaved() {
        Id me = UserInfo.getUserId();
        Integer keep = CandidateSearchConfig.get().recentSearchesKept;
        List<Saved_Search__c> recent = [
            SELECT Id, Name, Criteria_JSON__c, Natural_Language__c, Job__c, Is_Favourite__c, Last_Run__c, Run_Count__c
            FROM Saved_Search__c WHERE OwnerId = :me AND Is_Saved__c = false
            ORDER BY Last_Run__c DESC NULLS LAST LIMIT :keep
        ];
        List<Saved_Search__c> saved = [
            SELECT Id, Name, Criteria_JSON__c, Natural_Language__c, Job__c, Is_Favourite__c, Last_Run__c, Run_Count__c
            FROM Saved_Search__c WHERE OwnerId = :me AND Is_Saved__c = true
            ORDER BY Is_Favourite__c DESC, Last_Run__c DESC NULLS LAST LIMIT 100
        ];
        List<Saved_Search__c> favourites = new List<Saved_Search__c>();
        for (Saved_Search__c s : saved) if (s.Is_Favourite__c) favourites.add(s);
        return System.JSON.serialize(new Map<String, Object>{
            'recent' => recent, 'saved' => saved, 'favourites' => favourites
        });
    }

    @AuraEnabled
    public static Id saveSearch(String name, String criteriaJson, Boolean favourite) {
        if (String.isBlank(name)) throw fail('Give the search a name.');
        Map<String, Object> criteria;
        try {
            criteria = CriteriaService.parse(criteriaJson);
            CriteriaService.stripTrace(criteria);
            CriteriaService.validate(criteria);
        } catch (CriteriaService.CriteriaException e) {
            throw fail(e.getMessage());
        }
        String jobId = CriteriaService.str(criteria, 'jobId');
        Saved_Search__c s = new Saved_Search__c(
            Name = name.trim().abbreviate(80),
            Criteria_JSON__c = CriteriaService.serialize(criteria),
            Natural_Language__c = abbreviate(CriteriaService.str(criteria, 'naturalLanguage'), 255),
            Job__c = String.isBlank(jobId) ? null : Id.valueOf(jobId),
            Criteria_Hash__c = CriteriaService.hash(criteria),
            Is_Saved__c = true,
            Is_Favourite__c = favourite == true,
            Last_Run__c = System.now(),
            Run_Count__c = 0
        );
        try {
            insert s;
        } catch (DmlException e) {
            throw fail('Could not save the search. ' + dmlText(e));
        }
        return s.Id;
    }

    @AuraEnabled
    public static void setFavourite(Id savedSearchId, Boolean favourite) {
        if (savedSearchId == null) throw fail('No saved search was given.');
        try {
            update new Saved_Search__c(Id = savedSearchId, Is_Favourite__c = favourite == true);
        } catch (DmlException e) {
            throw fail('Could not update the favourite. ' + dmlText(e));
        }
    }

    /** action: opened, shortlisted, compared, added to pool, dismissed. */
    @AuraEnabled
    public static void logAction(Id auditId, String docId, String action) {
        if (auditId == null || String.isBlank(docId)) return;
        try {
            SearchAuditService.logAction(auditId, docId, action);
        } catch (SearchAuditService.SearchAuditException e) {
            throw fail(e.getMessage());
        } catch (Exception e) {
            // An audit failure never blocks the recruiter
            System.debug(LoggingLevel.WARN, 'Action not logged: ' + e.getMessage());
        }
    }

    // ═════════════════════════════════════════════════════════════
    // Compare and bulk actions
    // ═════════════════════════════════════════════════════════════

    @TestVisible private static final Integer COMPARE_MIN = 2;
    @TestVisible private static final Integer COMPARE_MAX = 4;
    @TestVisible private static final Integer BULK_MAX = 200;

    /** Optional Contact fields for compare: selected only when they exist in the org. */
    private static final List<String> COMPARE_FIELDS = new List<String>{
        'TR1__Candidate_Status__c', 'Date_Available__c', 'TR1__Date_Available__c', 'TR1__Last_Placement_Date__c',
        'TR1__Candidate_Summary__c'
    };

    /**
     * 2 to 4 candidates side by side (screen 4). Returns
     * { auditId, jobId, criteria: [{id, label, kind, weight}], candidates: [...], notices }.
     * Each candidate carries the TK score and met/not met per chip from the audit row, the AI summary and evidence
     * (when explained), skills, recent notes, pipeline flags for the audit's job and the profile fields that exist.
     * Without an auditId (or for a candidate not in it) the TK and AI parts are empty. Logs "Compared" on the audit.
     */
    @AuraEnabled
    public static String getCompareData(String contactIdsJson, Id auditId, String lang) {
        CsI18n.use(lang);
        List<Id> ids = contactIdList(contactIdsJson, COMPARE_MAX);
        if (ids.size() < COMPARE_MIN) throw fail('Pick ' + COMPARE_MIN + ' to ' + COMPARE_MAX + ' candidates to compare.');
        return System.JSON.serialize(candidateData(ids, auditId, 'compared'));
    }

    /**
     * One candidate for the candidate panel (Profile, Skills, Activity tabs): the same shape as one getCompareData
     * candidate, as { auditId, jobId, criteria, candidate, notices }. Logs "Opened" on the audit.
     */
    @AuraEnabled
    public static String getCandidateDetail(Id contactId, Id auditId, String lang) {
        CsI18n.use(lang);
        if (contactId == null || contactId.getSObjectType() != Contact.SObjectType) throw fail('This result has no Salesforce candidate record.');
        Map<String, Object> data = candidateData(new List<Id>{ contactId }, auditId, 'opened');
        List<Object> candidates = (List<Object>) data.remove('candidates');
        if (candidates.isEmpty()) throw fail('That candidate could not be found, or you do not have access to it.');
        data.put('candidate', candidates[0]);
        return System.JSON.serialize(data);
    }

    // ═════════════════════════════════════════════════════════════
    // Match to jobs (reverse match)
    // ═════════════════════════════════════════════════════════════

    /** Optional job fields shown in the list: selected only when they exist in the org. */
    private static final List<String> JOB_FIELDS = new List<String>{
        'TR1__Job_Title__c', 'TR1__Status__c', 'TR1__City__c', 'TR1__Account__r.Name'
    };

    /**
     * Jobs that match a candidate, ranked by Textkernel (searchWithUrl in the job environment with the candidate's
     * document). Returns { jobs: [{ jobId, name, title, status, city, account, scorePct, rank }], total }.
     * Jobs from another org or not visible to the user are left out.
     */
    @AuraEnabled
    public static String matchCandidateToJobs(String docId) {
        if (String.isBlank(docId)) throw fail('This result has no Textkernel document.');
        requireReadableDoc(docId);
        TkSearchClient.Result r;
        try {
            r = TkSearchClient.matchCandidateToJobs(docId, 25);
        } catch (TkSearchClient.TkException e) {
            throw fail('Matching jobs failed. ' + e.getMessage());
        }
        String org15 = UserInfo.getOrganizationId().left(15);
        Map<Id, TkSearchClient.Hit> byJob = new Map<Id, TkSearchClient.Hit>();
        List<Id> order = new List<Id>();
        for (TkSearchClient.Hit h : r.hits) {
            if (String.isBlank(h.docId) || !h.docId.contains('_') || !h.docId.startsWith(org15)) continue;
            Id jobId = idOrNull(h.docId.substringAfterLast('_'));
            if (jobId == null || byJob.containsKey(jobId)) continue;
            byJob.put(jobId, h);
            order.add(jobId);
        }
        List<Object> jobs = new List<Object>();
        if (!order.isEmpty()) {
            Map<String, Schema.SObjectField> fm = Schema.SObjectType.TR1__Job__c.fields.getMap();
            List<String> fields = new List<String>{ 'Id', 'Name' };
            for (String f : JOB_FIELDS) {
                String base = f.contains('.') ? f.substringBefore('.').replace('__r', '__c') : f;
                if (fm.containsKey(base.toLowerCase())) fields.add(f);
            }
            Set<Id> ids = byJob.keySet();
            Map<Id, SObject> recs = new Map<Id, SObject>(Database.query('SELECT ' + String.join(fields, ', ') + ' FROM TR1__Job__c WHERE Id IN :ids'));
            Integer rank = 0;
            for (Id jobId : order) {
                SObject j = recs.get(jobId);
                if (j == null) continue;
                rank++;
                TkSearchClient.Hit h = byJob.get(jobId);
                SObject acct = fields.contains('TR1__Account__r.Name') ? j.getSObject('TR1__Account__r') : null;
                jobs.add(new Map<String, Object>{
                    'jobId' => jobId,
                    'name' => j.get('Name'),
                    'title' => fields.contains('TR1__Job_Title__c') ? j.get('TR1__Job_Title__c') : null,
                    'status' => fields.contains('TR1__Status__c') ? j.get('TR1__Status__c') : null,
                    'city' => fields.contains('TR1__City__c') ? j.get('TR1__City__c') : null,
                    'account' => acct == null ? null : acct.get('Name'),
                    'scorePct' => h.scorePct,
                    'rank' => rank
                });
            }
        }
        return System.JSON.serialize(new Map<String, Object>{ 'jobs' => jobs, 'total' => r.total });
    }

    // ═════════════════════════════════════════════════════════════
    // CV tab
    // ═════════════════════════════════════════════════════════════

    /**
     * The candidate's CV as HTML from the Textkernel index (View Document Service). The LWC sanitises it and
     * highlights the search terms. Returns { docId, html }.
     */
    @AuraEnabled
    public static String getCandidateCv(String docId) {
        if (String.isBlank(docId)) throw fail('This result has no Textkernel document.');
        requireReadableDoc(docId);
        String html;
        try {
            html = TkSearchClient.viewDocument(docId);
        } catch (TkSearchClient.TkException e) {
            throw fail('The CV could not be loaded. ' + e.getMessage());
        }
        if (String.isBlank(html)) throw fail('Textkernel has no CV text for this candidate.');
        return System.JSON.serialize(new Map<String, Object>{ 'docId' => docId, 'html' => html });
    }

    /**
     * "Open original": a presigned link (15 minutes by default) to the candidate's CV file, from the BH4SF package
     * endpoint /TR1/api/v1/contact-documents/{id}/public-url. Its handler classes are public, so this calls the global
     * REST entry point TR1.RestApiEndpoint.doGet() with a request built here. Picks the default resume, else the
     * newest resume, else the newest document. Returns { url, name, extension, documentId }.
     */
    @AuraEnabled
    public static String getCandidateCvLink(Id contactId) {
        if (contactId == null) throw fail('This result has no Salesforce candidate record.');
        List<TR1__ContactDocument__c> docs = [
            SELECT Id, Name, TR1__Type__c, TR1__isDefault__c, CreatedDate
            FROM TR1__ContactDocument__c
            WHERE TR1__Contact__c = :contactId
            WITH USER_MODE
            ORDER BY CreatedDate DESC
            LIMIT 50
        ];
        TR1__ContactDocument__c pick = pickCv(docs);
        if (pick == null) throw fail('This candidate has no CV file.');

        RestRequest req = new RestRequest();
        req.requestURI = '/TR1/api/v1/contact-documents/' + pick.Id + '/public-url';
        req.httpMethod = 'GET';
        RestContext.request = req;
        RestContext.response = new RestResponse();
        try {
            TR1.RestApiEndpoint.doGet();
        } catch (Exception e) {
            throw fail('The CV file link could not be created: ' + e.getMessage());
        }
        Integer status = RestContext.response.statusCode;
        String body = RestContext.response.responseBody == null ? '' : RestContext.response.responseBody.toString().trim();
        if (status != null && status != 200) {
            String msg = null;
            try {
                Object parsed = System.JSON.deserializeUntyped(body);
                if (parsed instanceof Map<String, Object>) msg = (String) ((Map<String, Object>) parsed).get('message');
            } catch (Exception e) {
                msg = null;
            }
            throw fail('The CV file link could not be created (HTTP ' + status + ')' + (String.isBlank(msg) ? '.' : ': ' + msg));
        }
        // The package writes the link as the raw body, not JSON
        String url = body.removeStart('"').removeEnd('"');
        if (!url.startsWithIgnoreCase('http')) throw fail('The CV file link was not returned.');
        return System.JSON.serialize(new Map<String, Object>{
            'url' => url,
            'name' => pick.Name,
            'extension' => pick.Name == null ? null : pick.Name.substringAfterLast('.').toLowerCase(),
            'documentId' => pick.Id
        });
    }

    /** Default resume, else the newest resume, else the newest document (docs are newest first). */
    @TestVisible
    private static TR1__ContactDocument__c pickCv(List<TR1__ContactDocument__c> docs) {
        if (docs == null || docs.isEmpty()) return null;
        TR1__ContactDocument__c newestResume = null;
        for (TR1__ContactDocument__c d : docs) {
            Boolean resume = d.TR1__Type__c != null && d.TR1__Type__c.containsIgnoreCase('resume');
            if (resume && d.TR1__isDefault__c == true) return d;
            if (resume && newestResume == null) newestResume = d;
        }
        return newestResume != null ? newestResume : docs[0];
    }

    /** Shared by compare and the candidate panel. action is logged on the audit for each candidate found. */
    private static Map<String, Object> candidateData(List<Id> ids, Id auditId, String action) {
        Set<Id> idSet = new Set<Id>(ids);
        List<String> notices = new List<String>();

        Map<String, Object> criteria = null;
        Id jobId = null;
        Map<Id, Search_Audit_Result__c> rowByContact = new Map<Id, Search_Audit_Result__c>();
        if (auditId != null) {
            List<Search_Audit__c> audits = [SELECT Id, Criteria_JSON__c, Job__c FROM Search_Audit__c WHERE Id = :auditId LIMIT 1];
            if (audits.isEmpty()) throw fail('That search is no longer available.');
            jobId = audits[0].Job__c;
            try {
                criteria = CriteriaService.parse(audits[0].Criteria_JSON__c);
            } catch (Exception e) {
                notices.add(CsI18n.t('compareCriteriaUnreadable'));
            }
            for (Search_Audit_Result__c r : [
                SELECT Contact__c, TK_Doc_Id__c, Rank__c, TK_Score__c, TK_Score_Pct__c, TK_Query_Part_Scores__c,
                       TK_Criteria_Map__c, AI_Explanation__c, AI_Evidence_JSON__c, Pipeline_Flags__c, User_Action__c
                FROM Search_Audit_Result__c
                WHERE Search_Audit__c = :auditId AND Contact__c IN :idSet
                ORDER BY Rank__c ASC
            ]) {
                if (!rowByContact.containsKey(r.Contact__c)) rowByContact.put(r.Contact__c, r);
            }
        }

        Map<Id, SObject> contacts = compareContacts(idSet);
        Map<Id, List<String>> skills = skillsFor(idSet);
        Map<Id, List<String>> notes = notesFor(idSet);
        Map<Id, PipelineStatusService.Flags> flags = PipelineStatusService.flagsFor(jobId, idSet);
        notices.addAll(PipelineStatusService.warnings);

        List<Object> candidates = new List<Object>();
        Set<String> comparedDocIds = new Set<String>();
        for (Id cid : ids) {
            SObject c = contacts.get(cid);
            if (c == null) {
                notices.add(CsI18n.t('candidateNoAccess', new List<Object>{ cid }));
                continue;
            }
            Search_Audit_Result__c r = rowByContact.get(cid);
            String docId = r != null && String.isNotBlank(r.TK_Doc_Id__c) ? r.TK_Doc_Id__c : candidateDocId(cid);
            comparedDocIds.add(docId);

            Map<String, Object> cand = new Map<String, Object>{
                'contactId' => cid,
                'docId' => docId,
                'name' => c.get('Name'),
                'title' => c.get('Title'),
                'city' => c.get('MailingCity'),
                'owner' => c.getSObject('Owner') == null ? null : c.getSObject('Owner').get('Name'),
                'skills' => skills.containsKey(cid) ? skills.get(cid) : new List<String>(),
                'recentNotes' => notes.containsKey(cid) ? notes.get(cid) : new List<String>(),
                'inSearch' => r != null
            };
            Map<String, Object> profile = new Map<String, Object>();
            for (String f : comparePresent) {
                Object v = c.get(f);
                profile.put(f, v instanceof String ? (Object) ((String) v).abbreviate(1000) : v);
            }
            cand.put('profile', profile);

            if (r != null) {
                Map<String, List<String>> m = SearchAuditService.metAndNotMet(r.TK_Query_Part_Scores__c, r.TK_Criteria_Map__c);
                cand.put('rank', r.Rank__c);
                cand.put('score', r.TK_Score__c);
                cand.put('scorePct', r.TK_Score_Pct__c);
                cand.put('met', m.get('met'));
                cand.put('notMet', m.get('notMet'));
                cand.put('summary', r.AI_Explanation__c);
                cand.put('evidence', evidenceById(r.AI_Evidence_JSON__c));
                cand.put('userActions', String.isBlank(r.User_Action__c) ? new List<String>() : r.User_Action__c.split(';'));
            }

            PipelineStatusService.Flags f = flags.get(cid);
            cand.put('pipeline', new Map<String, Object>{
                'applied' => f != null && f.applied,
                'stage' => f == null ? null : f.stage,
                'shortlisted' => f != null && f.shortlisted,
                'placed' => f != null && f.placed,
                'placedDate' => f == null ? null : f.placedDate,
                'label' => f == null ? null : f.label()
            });
            candidates.add(cand);
        }

        if (auditId != null && !comparedDocIds.isEmpty()) {
            try {
                SearchAuditService.logActions(auditId, comparedDocIds, action);
            } catch (Exception e) {
                System.debug(LoggingLevel.WARN, 'Action "' + action + '" not logged: ' + e.getMessage());
            }
        }

        return new Map<String, Object>{
            'auditId' => auditId,
            'jobId' => jobId,
            'criteria' => compareCriteria(criteria),
            'candidates' => candidates,
            'notices' => notices
        };
    }

    /**
     * Shortlists the candidates on the job: a TR1__Application_V2__c at stage "Application" (API value; the label
     * users see is "Shortlisted"). Candidates already applied, shortlisted or placed on the job are skipped. Partial success:
     * one bad record never blocks the rest. Logs "Shortlisted" on the audit for each one added.
     * Returns { added, addedIds, skipped: [{contactId, name, reason}], failed: [{contactId, name, error}], message }.
     */
    @AuraEnabled
    public static String bulkAddToJob(Id jobId, String contactIdsJson, Id auditId, String lang) {
        CsI18n.use(lang);
        if (jobId == null) throw fail('Pick a job first.');
        List<Id> ids = contactIdList(contactIdsJson, BULK_MAX);
        if (ids.isEmpty()) throw fail('Select at least one candidate.');

        List<TR1__Job__c> jobs = [SELECT Id, Name FROM TR1__Job__c WHERE Id = :jobId LIMIT 1];
        if (jobs.isEmpty()) throw fail('That job could not be found, or you do not have access to it.');

        Map<Id, Contact> names = new Map<Id, Contact>([SELECT Id, Name FROM Contact WHERE Id IN :ids]);
        Map<Id, PipelineStatusService.Flags> flags = PipelineStatusService.flagsFor(jobId, new Set<Id>(ids));

        BulkOutcome out = new BulkOutcome(names);
        List<Id> toAdd = new List<Id>();
        List<SObject> records = new List<SObject>();
        for (Id cid : ids) {
            if (!names.containsKey(cid)) {
                out.skip(cid, CsI18n.t('skipNoAccess'), false);
                continue;
            }
            PipelineStatusService.Flags f = flags.get(cid);
            if (f != null && f.hasAny()) {
                out.skip(cid, CsI18n.t('skipOnJob', new List<Object>{ f.label() }), true);
                continue;
            }
            toAdd.add(cid);
            records.add(shortlistRecord(jobId, cid));
        }
        out.insertAll(toAdd, records);
        out.logTo(auditId, 'shortlisted');
        return out.toJson(jobs[0].Name, 'alreadyOnJobCount');
    }

    /**
     * Adds the candidates to a talent pool (TR1__Call_List_Member__c on TR1__Call_List__c, as callListMatchViewer
     * does). Existing members are skipped. Partial success, and "Added to pool" logged on the audit.
     * Returns the same shape as bulkAddToJob.
     */
    @AuraEnabled
    public static String bulkAddToTalentPool(Id poolId, String contactIdsJson, Id auditId, String lang) {
        CsI18n.use(lang);
        if (poolId == null) throw fail('Pick a talent pool first.');
        List<Id> ids = contactIdList(contactIdsJson, BULK_MAX);
        if (ids.isEmpty()) throw fail('Select at least one candidate.');

        List<TR1__Call_List__c> pools = [SELECT Id, Name FROM TR1__Call_List__c WHERE Id = :poolId LIMIT 1];
        if (pools.isEmpty()) throw fail('That talent pool could not be found, or you do not have access to it.');

        Map<Id, Contact> names = new Map<Id, Contact>([SELECT Id, Name FROM Contact WHERE Id IN :ids]);
        Set<Id> members = new Set<Id>();
        for (TR1__Call_List_Member__c m : [
            SELECT TR1__Contact__c FROM TR1__Call_List_Member__c WHERE TR1__Call_List__c = :poolId AND TR1__Contact__c IN :ids
        ]) {
            members.add(m.TR1__Contact__c);
        }

        BulkOutcome out = new BulkOutcome(names);
        List<Id> toAdd = new List<Id>();
        List<SObject> records = new List<SObject>();
        for (Id cid : ids) {
            if (!names.containsKey(cid)) {
                out.skip(cid, CsI18n.t('skipNoAccess'), false);
            } else if (members.contains(cid)) {
                out.skip(cid, CsI18n.t('skipInPool'), true);
            } else {
                toAdd.add(cid);
                records.add(new TR1__Call_List_Member__c(TR1__Call_List__c = poolId, TR1__Contact__c = cid));
            }
        }
        out.insertAll(toAdd, records);
        out.logTo(auditId, 'added to pool');
        return out.toJson(pools[0].Name, 'alreadyInPoolCount');
    }

    /** Objects the tray's job and talent pool pickers may search, with the extra field shown under the name. */
    private static final Map<String, String> PICKABLE = new Map<String, String>{
        'TR1__Job__c' => 'TR1__Job_Title__c',
        'TR1__Call_List__c' => null
    };

    /**
     * Record search for the tray pickers (replaces lightning-record-picker): up to 8 jobs or talent pools whose
     * Name (or job title) contains the term, most recently changed first. A blank term returns the most recent.
     * A record Id as the term returns that record (to label a preselected job). Returns [{id, name, sub}].
     */
    @AuraEnabled
    public static String searchRecords(String objectApiName, String term) {
        if (!PICKABLE.containsKey(objectApiName)) throw fail('Search is not available for ' + objectApiName + '.');
        Schema.SObjectType t = Schema.getGlobalDescribe().get(objectApiName);
        if (t == null) throw fail(objectApiName + ' is not in this org.');
        Map<String, Schema.SObjectField> fm = t.getDescribe().fields.getMap();
        String subField = PICKABLE.get(objectApiName);
        if (subField != null && !fm.containsKey(subField.toLowerCase())) subField = null;
        Boolean subFilterable = subField != null && fm.get(subField.toLowerCase()).getDescribe().isFilterable();

        String q = term == null ? '' : term.trim();
        Id recordId = idOrNull(q);
        String pattern = '%' + q.replace('%', '').replace('_', '\\_') + '%';
        String soql = 'SELECT Id, Name' + (subField == null ? '' : ', ' + subField) + ' FROM ' + objectApiName;
        if (recordId != null && recordId.getSObjectType() == t) {
            soql += ' WHERE Id = :recordId';
        } else if (String.isNotBlank(q)) {
            soql += ' WHERE (Name LIKE :pattern' + (subFilterable ? ' OR ' + subField + ' LIKE :pattern' : '') + ')';
        }
        soql += ' ORDER BY LastModifiedDate DESC LIMIT 8';

        List<Object> out = new List<Object>();
        try {
            for (SObject r : Database.query(soql)) {
                out.add(new Map<String, Object>{
                    'id' => r.Id,
                    'name' => r.get('Name'),
                    'sub' => subField == null ? null : r.get(subField)
                });
            }
        } catch (QueryException e) {
            throw fail('Search failed: ' + e.getMessage());
        }
        return System.JSON.serialize(out);
    }

    /** Collects the per-candidate result of a bulk action. */
    private class BulkOutcome {
        public Map<Id, Contact> names;
        public List<Id> addedIds = new List<Id>();
        public List<Object> skipped = new List<Object>();
        public List<Object> failed = new List<Object>();

        public BulkOutcome(Map<Id, Contact> names) {
            this.names = names;
        }

        public void skip(Id cid, String reason, Boolean already) {
            skipped.add(new Map<String, Object>{ 'contactId' => cid, 'name' => nameOf(cid), 'reason' => reason, 'already' => already });
        }

        public void insertAll(List<Id> cids, List<SObject> records) {
            if (records.isEmpty()) return;
            List<Database.SaveResult> results = Database.insert(records, false);
            for (Integer i = 0; i < results.size(); i++) {
                if (results[i].isSuccess()) {
                    addedIds.add(cids[i]);
                } else {
                    List<String> msgs = new List<String>();
                    for (Database.Error e : results[i].getErrors()) {
                        msgs.add((e.getFields().isEmpty() ? '' : '[' + String.join(e.getFields(), ', ') + '] ') + e.getMessage());
                    }
                    failed.add(new Map<String, Object>{ 'contactId' => cids[i], 'name' => nameOf(cids[i]), 'error' => String.join(msgs, '; ') });
                }
            }
        }

        /** Never lets an audit failure fail the action. */
        public void logTo(Id auditId, String action) {
            if (auditId == null || addedIds.isEmpty()) return;
            try {
                Map<Id, String> docs = new Map<Id, String>();
                for (Search_Audit_Result__c r : [
                    SELECT Contact__c, TK_Doc_Id__c FROM Search_Audit_Result__c
                    WHERE Search_Audit__c = :auditId AND Contact__c IN :addedIds
                ]) {
                    docs.put(r.Contact__c, r.TK_Doc_Id__c);
                }
                Set<String> docIds = new Set<String>();
                for (Id cid : addedIds) docIds.add(docs.containsKey(cid) ? docs.get(cid) : candidateDocId(cid));
                SearchAuditService.logActions(auditId, docIds, action);
            } catch (Exception e) {
                System.debug(LoggingLevel.WARN, 'Bulk action not logged: ' + e.getMessage());
            }
        }

        public String nameOf(Id cid) {
            return names.containsKey(cid) ? names.get(cid).Name : null;
        }

        /** For example "Added 3 candidates to J-0142. 1 already on the job. 1 could not be added." (CsI18n.lang) */
        public String toJson(String target, String alreadyKey) {
            List<String> parts = new List<String>{ CsI18n.plural('addedToJob', addedIds.size(), new List<Object>{ addedIds.size(), target }) };
            Integer already = 0;
            for (Object o : skipped) {
                Object flag = ((Map<String, Object>) o).get('already');
                if (flag instanceof Boolean && (Boolean) flag) already++;
            }
            if (already > 0) parts.add(CsI18n.t(alreadyKey, new List<Object>{ already }));
            if (skipped.size() > already) parts.add(CsI18n.t('notFoundCount', new List<Object>{ skipped.size() - already }));
            if (!failed.isEmpty()) parts.add(CsI18n.t('couldNotAddCount', new List<Object>{ failed.size() }));
            return System.JSON.serialize(new Map<String, Object>{
                'added' => addedIds.size(),
                'addedIds' => addedIds,
                'skipped' => skipped,
                'failed' => failed,
                'message' => String.join(parts, ' ')
            });
        }
    }

    /** Parses a JSON list of Contact Ids: de-duplicated, in order, only 003 ids, at most max. */
    @TestVisible
    private static List<Id> contactIdList(String contactIdsJson, Integer max) {
        List<Object> raw;
        try {
            raw = (List<Object>) System.JSON.deserializeUntyped(String.isBlank(contactIdsJson) ? '[]' : contactIdsJson);
        } catch (Exception e) {
            throw fail('contactIdsJson must be a JSON list of Contact Ids.');
        }
        List<Id> out = new List<Id>();
        Set<Id> seen = new Set<Id>();
        for (Object o : raw) {
            Id cid = idOrNull(o == null ? null : String.valueOf(o));
            if (cid == null || cid.getSObjectType() != Contact.SObjectType || seen.contains(cid)) continue;
            seen.add(cid);
            out.add(cid);
        }
        if (out.size() > max) throw fail('Select at most ' + max + ' candidates at a time.');
        return out;
    }

    /**
     * Shortlist = application at the "Application" stage. Built dynamically with the configured candidate lookup
     * (Application_Candidate_Field__c, TR1__Applicant__c), so a field that differs in an org fails that record
     * readably instead of failing the class deploy.
     */
    private static SObject shortlistRecord(Id jobId, Id contactId) {
        TR1__Application_V2__c rec = new TR1__Application_V2__c(TR1__Job__c = jobId, TR1__Stage__c = PipelineStatusService.SHORTLIST_STAGE);
        rec.put(CandidateSearchConfig.get().applicationCandidateField, contactId);
        return rec;
    }

    /** Doc id of a candidate in the index: 15-char org Id + "_" + Contact Id (as seen on tksf_bh4sf_tso_cv). */
    private static String candidateDocId(Id contactId) {
        return UserInfo.getOrganizationId().left(15) + '_' + contactId;
    }

    /** Set by compareContacts: the COMPARE_FIELDS that exist in this org. */
    private static List<String> comparePresent = new List<String>();

    private static Map<Id, SObject> compareContacts(Set<Id> ids) {
        Map<String, Schema.SObjectField> fm = Schema.SObjectType.Contact.fields.getMap();
        List<String> fields = new List<String>{ 'Id', 'Name', 'Title', 'MailingCity', 'Owner.Name' };
        comparePresent = new List<String>();
        for (String f : COMPARE_FIELDS) if (fm.containsKey(f.toLowerCase())) comparePresent.add(f);
        fields.addAll(comparePresent);
        return new Map<Id, SObject>(Database.query('SELECT ' + String.join(fields, ', ') + ' FROM Contact WHERE Id IN :ids'));
    }

    /** The chips, as compare row headers. */
    private static List<Object> compareCriteria(Map<String, Object> criteria) {
        List<Object> out = new List<Object>();
        if (criteria == null) return out;
        for (Object o : CriteriaService.items(criteria)) {
            Map<String, Object> it = (Map<String, Object>) o;
            out.add(new Map<String, Object>{
                'id' => it.get('id'), 'label' => it.get('label'), 'kind' => it.get('kind'), 'weight' => it.get('weight')
            });
        }
        return out;
    }

    /** AI_Evidence_JSON__c ([{id, met, evidence, source}]) keyed by chip id. */
    private static Map<String, Object> evidenceById(String evidenceJson) {
        Map<String, Object> out = new Map<String, Object>();
        if (String.isBlank(evidenceJson)) return out;
        try {
            for (Object o : (List<Object>) System.JSON.deserializeUntyped(evidenceJson)) {
                if (!(o instanceof Map<String, Object>)) continue;
                Map<String, Object> e = (Map<String, Object>) o;
                if (e.get('id') != null) out.put(String.valueOf(e.get('id')), e);
            }
        } catch (Exception e) {
            System.debug(LoggingLevel.WARN, 'Evidence not readable: ' + e.getMessage());
        }
        return out;
    }

    // ═════════════════════════════════════════════════════════════
    // Shared search completion
    // ═════════════════════════════════════════════════════════════

    private class SearchRun {
        public Map<String, Object> criteria;
        public Map<String, Object> trace = new Map<String, Object>();
        public List<String> criteriaIds = new List<String>();
        /** Location chips sent in the query string: met by every result. */
        public List<String> queryCriteriaIds = new List<String>();
        /** Excluded chips (and the placed-recently exclusion) sent as -field:value in the query string. */
        public List<String> excludedCriteriaIds = new List<String>();
        public List<String> notices = new List<String>();
        public TkSearchClient.Result result;
        public Id auditId;
        public String recentName;
    }

    /** Audit (page 1 parent sync, children in the Queueable), pipeline flags, rows, SearchResponse JSON. */
    private static String finish(SearchRun s) {
        TkSearchClient.Result r = s.result;
        Boolean firstPage = s.auditId == null;
        String criteriaJson = storedCriteriaJson(s.criteria);
        Id jobId = idOrNull(CriteriaService.str(s.criteria, 'jobId'));

        // The index can hold documents from other Salesforce orgs (seen on tksf_bh4sf_tso_cv): hide them, and never
        // write a lookup to a Contact that is not in this org (the audit row insert would fail)
        String org15 = UserInfo.getOrganizationId().left(15);
        Set<String> foreign = new Set<String>();
        Set<Id> contactIds = new Set<Id>();
        for (TkSearchClient.Hit h : r.hits) {
            if (String.isNotBlank(h.docId) && h.docId.contains('_') && !h.docId.startsWith(org15)) {
                foreign.add(h.docId);
                h.contactId = null;
            }
            if (h.contactId != null) contactIds.add(h.contactId);
        }
        Map<Id, Contact> contacts = contactsFor(contactIds);
        if (!foreign.isEmpty()) {
            s.notices.add(CsI18n.plural('foreignHidden', foreign.size(), new List<Object>{ foreign.size() }));
        }

        // Textkernel returns every candidate in the index (accessRoles: all). Keep only those this user can read in
        // Salesforce (contactsFor runs with sharing): the others never reach the page or the audit. Documents with
        // no Contact are dropped too, since their access cannot be checked.
        // How many Textkernel returned, before any are dropped: paging (nextOffset) counts from it
        Integer returned = r.hits.size();
        List<TkSearchClient.Hit> readable = new List<TkSearchClient.Hit>();
        Integer restricted = 0;
        for (TkSearchClient.Hit h : r.hits) {
            if (foreign.contains(h.docId)) continue;
            if (h.contactId == null || !contacts.containsKey(h.contactId)) {
                restricted++;
                continue;
            }
            readable.add(h);
        }
        r.hits = readable;
        if (restricted > 0) {
            s.notices.add(CsI18n.plural('restrictedHidden', restricted, new List<Object>{ restricted }));
        }

        Map<Id, PipelineStatusService.Flags> flags = PipelineStatusService.flagsFor(jobId, contacts.keySet());
        s.notices.addAll(PipelineStatusService.warnings);
        Integer recentDays = placedWithinDays(s.criteria);

        Boolean hidePipeline = CriteriaService.exclusions(s.criteria).get('pipelineForJob') == true;
        Set<String> hidden = new Set<String>();
        for (TkSearchClient.Hit h : r.hits) {
            PipelineStatusService.Flags f = h.contactId == null ? null : flags.get(h.contactId);
            if (hidePipeline && f != null && f.hasAny()) hidden.add(h.docId);
        }

        // Page 1: the parent, synchronously, so its Id goes back to the LWC
        if (firstPage) {
            try {
                String aiError = s.trace == null ? null : CriteriaService.str(s.trace, 'aiError');
                Search_Audit__c a = SearchAuditService.newAudit(
                    auditStart(s, criteriaJson, jobId), r, aiError == null ? 'Success' : 'AI error', aiError
                );
                insert a;
                s.auditId = a.Id;
            } catch (Exception e) {
                System.debug(LoggingLevel.ERROR, 'Search audit not created: ' + e.getMessage());
                s.notices.add(CsI18n.t('notAudited', new List<Object>{ e.getMessage() }));
            }
        }

        if (s.auditId != null) {
            try {
                SearchAuditWriter w = new SearchAuditWriter();
                w.auditId = s.auditId;
                w.firstPage = firstPage;
                List<String> auditIds = new List<String>(s.criteriaIds);
                for (String id : s.queryCriteriaIds) auditIds.add('q:' + id);
                for (String id : s.excludedCriteriaIds) auditIds.add('x:' + id);
                w.rows = SearchAuditService.resultRows(s.auditId, r, auditIds, flags, hidden);
                w.appendRequestXml = firstPage ? null : r.requestXml;
                w.rawResponse = firstPage ? r.responseXml : null;
                if (firstPage) w.recent = recent(s, criteriaJson, jobId);
                System.enqueueJob(w);
            } catch (Exception e) {
                SearchAuditService.recordError(s.auditId, 'Audit error', e.getMessage());
            }
        }

        List<Object> rows = new List<Object>();
        Integer pos = 0;
        for (TkSearchClient.Hit h : r.hits) {
            pos++;
            if (hidden.contains(h.docId) || foreign.contains(h.docId)) continue;
            Map<String, Object> rowOut = row(h, r.offset + pos, s.criteriaIds, contacts.get(h.contactId), flags.get(h.contactId), recentDays);
            rowOut.put('queryCriteriaIds', s.queryCriteriaIds);
            rowOut.put('excludedCriteriaIds', s.excludedCriteriaIds);
            rows.add(rowOut);
        }

        List<Object> facets = new List<Object>();
        for (TkSearchClient.Facet f : r.facets) {
            List<Object> values = new List<Object>();
            for (TkSearchClient.FacetValue v : f.values) values.add(new Map<String, Object>{ 'value' => v.value, 'count' => v.count });
            facets.add(new Map<String, Object>{ 'field' => f.field, 'values' => values });
        }

        Integer pageSize = r.pageSize == null ? returned : r.pageSize;
        return System.JSON.serialize(new Map<String, Object>{
            'auditId' => s.auditId,
            'criteria' => s.criteria,
            'requestXml' => r.requestXml,
            'total' => r.total,
            'hasMore' => r.hasMore,
            'offset' => r.offset,
            'nextOffset' => r.offset + returned,
            'pageSize' => pageSize,
            'hiddenCount' => hidden.size(),
            // Map: the Contact field(s) the coordinates were read from, so an empty map can say where it looked
            'coordinatesFields' => geoFields(),
            // More than half a page hidden by the pipeline exclusion: the LWC loads the next page straight away (section 8)
            'autoLoadMore' => r.hasMore && (hidden.size() + restricted) * 2 > pageSize,
            'facets' => facets,
            'rows' => rows,
            'notices' => s.notices,
            'error' => null
        });
    }

    /** TK failed: record an audit with Status TK error and return the message instead of throwing (which would roll it back). */
    private static String searchFailed(SearchRun s, String message) {
        Id auditId = s.auditId;
        Map<String, Object> criteria = s.criteria == null ? new Map<String, Object>() : s.criteria;
        if (auditId == null) {
            try {
                Search_Audit__c a = SearchAuditService.newAudit(
                    auditStart(s, CriteriaService.serialize(criteria), idOrNull(CriteriaService.str(criteria, 'jobId'))),
                    null, 'TK error', message
                );
                insert a;
                auditId = a.Id;
            } catch (Exception e) {
                System.debug(LoggingLevel.ERROR, 'Failed search not audited: ' + e.getMessage());
            }
        } else {
            SearchAuditService.recordError(auditId, 'TK error', message);
        }
        return System.JSON.serialize(new Map<String, Object>{
            'auditId' => auditId,
            'criteria' => criteria,
            'total' => 0,
            'hasMore' => false,
            'offset' => 0,
            'rows' => new List<Object>(),
            'facets' => new List<Object>(),
            'notices' => s.notices,
            'error' => 'The search could not run: ' + message
        });
    }

    private static Map<String, Object> row(
        TkSearchClient.Hit h, Integer rank, List<String> criteriaIds, Contact c,
        PipelineStatusService.Flags f, Integer recentDays
    ) {
        List<Integer> flagsOut = new List<Integer>();
        for (Decimal d : h.queryPartScores) flagsOut.add(d != null && d > 0 ? 1 : 0);

        Date lastPlaced = c == null ? null : dateField(c, 'TR1__Last_Placement_Date__c');
        Boolean placedRecently = lastPlaced != null && lastPlaced >= Date.today().addDays(-(recentDays == null ? 30 : recentDays));

        Map<String, Object> pipeline = new Map<String, Object>{
            'applied' => f != null && f.applied,
            'stage' => f == null ? null : f.stage,
            'shortlisted' => f != null && f.shortlisted,
            'placed' => f != null && f.placed,
            'placedDate' => f == null ? null : f.placedDate,
            'placedRecently' => placedRecently,
            'label' => f == null ? null : f.label()
        };

        List<Decimal> latLng = coordinatesOf(c);
        return new Map<String, Object>{
            'docId' => h.docId,
            'contactId' => h.contactId,
            'rank' => rank,
            'score' => h.score,
            'scorePct' => h.scorePct,
            'queryPartFlags' => flagsOut,
            'queryPartScores' => h.queryPartScores,
            'criteriaIds' => criteriaIds,
            'name' => c != null ? c.Name : firstValue(h.fields, 'fullname'),
            'title' => c != null && String.isNotBlank(c.Title) ? c.Title : firstValue(h.fields, 'recent_jobtitles'),
            'city' => c != null && String.isNotBlank(c.MailingCity) ? c.MailingCity : firstValue(h.fields, 'city'),
            'distance' => null,
            // Map view: the Contact's coordinates (geoFields), or null
            'lat' => latLng[0],
            'lng' => latLng[1],
            'highlights' => h.highlights,
            // Textkernel profile fields for the panel's Profile tab (TK_Result_Fields__c)
            'fields' => h.fields,
            'pipeline' => pipeline
        };
    }

    private static SearchAuditService.AuditStart auditStart(SearchRun s, String criteriaJson, Id jobId) {
        Map<String, Object> t = s.trace == null ? new Map<String, Object>() : s.trace;
        SearchAuditService.AuditStart a = new SearchAuditService.AuditStart();
        a.searchType = t.get('searchType') == null ? 'Manual' : String.valueOf(t.get('searchType'));
        a.jobId = jobId;
        a.parentAuditId = idOrNull(CriteriaService.str(t, 'parentAuditId'));
        a.savedSearchId = idOrNull(CriteriaService.str(t, 'savedSearchId'));
        a.naturalLanguage = CriteriaService.str(t, 'naturalLanguage');
        if (a.naturalLanguage == null && s.criteria != null) a.naturalLanguage = CriteriaService.str(s.criteria, 'naturalLanguage');
        a.aiProposedJson = CriteriaService.str(t, 'proposedJson');
        a.aiReply = CriteriaService.str(t, 'aiReply');
        a.promptTemplate = CriteriaService.str(t, 'promptTemplate');
        a.aiModel = CriteriaService.str(t, 'model');
        a.aiInputTokens = intOrNull(t.get('inputTokens'));
        a.aiOutputTokens = intOrNull(t.get('outputTokens'));
        a.aiDurationMs = t.get('durationMs') == null ? null : Long.valueOf(String.valueOf(t.get('durationMs')));
        a.criteriaJson = criteriaJson;
        return a;
    }

    private static SearchAuditWriter.RecentSearch recent(SearchRun s, String criteriaJson, Id jobId) {
        // A search run from a saved search updates that record's run stats, not the recent list
        if (s.trace != null && s.trace.get('savedSearchId') != null) return null;
        SearchAuditWriter.RecentSearch rs = new SearchAuditWriter.RecentSearch();
        rs.criteriaJson = criteriaJson;
        rs.naturalLanguage = CriteriaService.str(s.criteria, 'naturalLanguage');
        rs.jobId = jobId;
        rs.criteriaHash = CriteriaService.hash(s.criteria);
        rs.name = s.recentName;
        if (String.isBlank(rs.name)) rs.name = rs.naturalLanguage;
        if (String.isBlank(rs.name)) {
            List<String> labels = new List<String>();
            for (Object o : CriteriaService.items(s.criteria)) {
                if (labels.size() < 3) labels.add(CriteriaService.str((Map<String, Object>) o, 'label'));
            }
            rs.name = String.join(labels, ', ');
        }
        return rs;
    }

    private static void putUsage(Map<String, Object> trace, SearchAiService.Usage u) {
        if (u == null) return;
        trace.put('proposedJson', u.proposedJson);
        trace.put('model', u.model);
        trace.put('inputTokens', u.inputTokens);
        trace.put('outputTokens', u.outputTokens);
        trace.put('durationMs', u.durationMs);
        trace.put('attempts', u.attempts);
    }

    /**
     * Criteria JSON for Criteria_JSON__c and the recent search (Long Text 131072). If a long job-match query does not
     * fit, the stored copy drops each part's verbatim XML (the chips, fields and values stay, so it still explains
     * and re-runs). The LWC always gets the full criteria.
     */
    @TestVisible
    private static String storedCriteriaJson(Map<String, Object> criteria) {
        String full = CriteriaService.serialize(criteria);
        if (full.length() <= SearchAuditService.LONG_TEXT_MAX) return full;
        Map<String, Object> slim = (Map<String, Object>) System.JSON.deserializeUntyped(full);
        for (Object o : CriteriaService.items(slim)) {
            Object raw = ((Map<String, Object>) o).get('raw');
            if (raw instanceof Map<String, Object>) ((Map<String, Object>) raw).remove('xml');
        }
        return CriteriaService.serialize(slim);
    }

    /** searchWithUrl result: one chip per generated part, in the order TK returned them. */
    private static List<String> idsInOrder(Map<String, Object> criteria) {
        List<String> ids = new List<String>();
        for (Object o : CriteriaService.items(criteria)) ids.add(CriteriaService.str((Map<String, Object>) o, 'id'));
        return ids;
    }

    private static Map<Id, Contact> contactsFor(Set<Id> ids) {
        if (ids.isEmpty()) return new Map<Id, Contact>();
        Boolean hasLastPlacement = Schema.SObjectType.Contact.fields.getMap().containsKey('tr1__last_placement_date__c');
        List<String> geo = geoFields();
        String soql = 'SELECT Id, Name, Title, MailingCity' + (hasLastPlacement ? ', TR1__Last_Placement_Date__c' : '')
            + (geo == null ? '' : ', ' + String.join(geo, ', '))
            + ' FROM Contact WHERE Id IN :ids';
        return new Map<Id, Contact>((List<Contact>) Database.query(soql));
    }

    private static List<String> geoFieldsCache;

    /**
     * The Contact fields with the candidate's coordinates, for the map, or null when there are none:
     * [coordinates] for one text field holding "latitude, longitude" (Contact_Coordinates_Field__c, by default the
     * Sirenum package's sirenum__Home_Coordinates__c), else [latitude, longitude] from Contact_Latitude_Field__c /
     * Contact_Longitude_Field__c, else a custom Geolocation field (the package's preferred), else MailingLatitude /
     * MailingLongitude.
     */
    @TestVisible
    private static List<String> geoFields() {
        if (geoFieldsCache != null) return geoFieldsCache.isEmpty() ? null : geoFieldsCache;
        Map<String, Schema.SObjectField> fm = Schema.SObjectType.Contact.fields.getMap();
        CandidateSearchConfig cfg = CandidateSearchConfig.get();
        List<String> found = new List<String>();
        Schema.SObjectField coords = String.isBlank(cfg.contactCoordinatesField) ? null : fm.get(cfg.contactCoordinatesField.toLowerCase());
        if (coords != null && coords.getDescribe().getType() == Schema.DisplayType.LOCATION) {
            // A Geolocation field (shown as "51.52189, -0.10733"): query its latitude and longitude parts
            String base = coords.getDescribe().getName().removeEndIgnoreCase('__c');
            found = new List<String>{ base + '__Latitude__s', base + '__Longitude__s' };
        } else if (coords != null) {
            // A text field holding "latitude, longitude"
            found = new List<String>{ cfg.contactCoordinatesField };
        } else if (String.isNotBlank(cfg.contactLatitudeField) && String.isNotBlank(cfg.contactLongitudeField)
                && fm.containsKey(cfg.contactLatitudeField.toLowerCase()) && fm.containsKey(cfg.contactLongitudeField.toLowerCase())) {
            found = new List<String>{ cfg.contactLatitudeField, cfg.contactLongitudeField };
        } else {
            String custom;
            for (String key : fm.keySet()) {
                Schema.DescribeFieldResult d = fm.get(key).getDescribe();
                if (!d.isCustom() || d.getType() != Schema.DisplayType.LOCATION) continue;
                String base = d.getName().removeEndIgnoreCase('__c');
                if (!fm.containsKey((base + '__Latitude__s').toLowerCase())) continue;
                // The package's field wins over any other custom one
                if (custom == null || base.startsWithIgnoreCase('TR1__')) custom = base;
            }
            if (custom != null) {
                found = new List<String>{ custom + '__Latitude__s', custom + '__Longitude__s' };
            } else if (fm.containsKey('mailinglatitude') && fm.containsKey('mailinglongitude')) {
                found = new List<String>{ 'MailingLatitude', 'MailingLongitude' };
            }
        }
        geoFieldsCache = found;
        return found.isEmpty() ? null : found;
    }

    /** "51.52189, -0.10733" (or space-separated) as [latitude, longitude]; nulls when it is not a valid pair. */
    @TestVisible
    private static List<Decimal> parseCoordinates(String text) {
        List<Decimal> none = new List<Decimal>{ null, null };
        if (String.isBlank(text)) return none;
        List<String> parts = text.trim().split('[\\s,;]+');
        if (parts.size() != 2) return none;
        try {
            Decimal lat = Decimal.valueOf(parts[0]);
            Decimal lng = Decimal.valueOf(parts[1]);
            if (Math.abs(lat) > 90 || Math.abs(lng) > 180 || (lat == 0 && lng == 0)) return none;
            return new List<Decimal>{ lat, lng };
        } catch (Exception e) {
            return none;
        }
    }

    /** Latitude and longitude of the Contact for the map, or nulls. */
    private static List<Decimal> coordinatesOf(Contact c) {
        List<String> geo = geoFields();
        if (c == null || geo == null) return new List<Decimal>{ null, null };
        if (geo.size() == 1) {
            Object value;
            try {
                value = c.get(geo[0]);
            } catch (Exception e) {
                value = null;
            }
            if (value instanceof Location) {
                Location loc = (Location) value;
                if (loc.getLatitude() == null || loc.getLongitude() == null) return new List<Decimal>{ null, null };
                return parseCoordinates(String.valueOf(loc.getLatitude()) + ', ' + String.valueOf(loc.getLongitude()));
            }
            return parseCoordinates(value == null ? null : String.valueOf(value));
        }
        try {
            Object lat = c.get(geo[0]);
            Object lng = c.get(geo[1]);
            if (lat == null || lng == null) return new List<Decimal>{ null, null };
            // Geolocation and Mailing coordinates come back as Double: convert through text
            return new List<Decimal>{ Decimal.valueOf(String.valueOf(lat)), Decimal.valueOf(String.valueOf(lng)) };
        } catch (Exception e) {
            return new List<Decimal>{ null, null };
        }
    }

    private static Integer placedWithinDays(Map<String, Object> criteria) {
        Object v = CriteriaService.exclusions(criteria).get('placedWithinDays');
        return v == null ? null : Integer.valueOf(String.valueOf(v));
    }

    private static String jobName(SObject job) {
        String title = null;
        try {
            title = (String) job.get('TR1__Job_Title__c');
        } catch (SObjectException e) {
            title = null;
        }
        String name = (String) job.get('Name');
        return String.isBlank(title) ? name : name + ' (' + title + ')';
    }

    private static Date dateField(SObject rec, String field) {
        try {
            Object v = rec.get(field);
            return v instanceof Date ? (Date) v : null;
        } catch (SObjectException e) {
            return null;
        }
    }

    private static String firstValue(Map<String, List<String>> m, String key) {
        return m.containsKey(key) && !m.get(key).isEmpty() ? m.get(key)[0] : null;
    }

    /**
     * Textkernel shows any document to the service account, so calls that take a docId check that it belongs to this
     * org and that the user can read its Contact (with sharing) before asking Textkernel for it.
     */
    @TestVisible
    private static void requireReadableDoc(String docId) {
        String org15 = UserInfo.getOrganizationId().left(15);
        Id cid = docId != null && docId.startsWith(org15 + '_') ? idOrNull(docId.substringAfter('_')) : null;
        Boolean readable = cid != null && cid.getSObjectType() == Contact.SObjectType && [SELECT COUNT() FROM Contact WHERE Id = :cid] > 0;
        if (!readable) throw fail(CsI18n.t('noAccessCandidate'));
    }

    private static Id idOrNull(String s) {
        if (String.isBlank(s)) return null;
        try {
            return Id.valueOf(s);
        } catch (Exception e) {
            return null;
        }
    }

    private static Integer intOrNull(Object v) {
        return v == null ? null : Integer.valueOf(String.valueOf(v));
    }

    private static String abbreviate(String s, Integer max) {
        return s == null ? null : s.abbreviate(max);
    }

    /** Same as EnrichmentApplyController.dmlText (private there). */
    private static String dmlText(DmlException e) {
        List<String> parts = new List<String>();
        for (Integer i = 0; i < e.getNumDml(); i++) {
            List<String> fields = e.getDmlFieldNames(i);
            parts.add((fields.isEmpty() ? '' : '[' + String.join(fields, ', ') + '] ') + e.getDmlMessage(i) + ' (' + e.getDmlType(i) + ')');
        }
        return parts.isEmpty() ? e.getMessage() : String.join(parts, '; ');
    }

    // ═════════════════════════════════════════════════════════════
    // Result list columns (Salesforce fields)
    // ═════════════════════════════════════════════════════════════

    /** Contact field set the admin maintains in Setup: the Salesforce fields users can add to the result list. */
    @TestVisible private static final String COLUMN_FIELD_SET = 'Candidate_Search_Columns';
    @TestVisible private static final Integer COLUMN_MAX_CONTACTS = 200;

    /**
     * The Salesforce fields users can add as result columns: the members of the Contact field set
     * Candidate_Search_Columns that this user can read. Returns [{ path, label, type }]; [] when the field set is missing.
     */
    @AuraEnabled(cacheable=true)
    public static String getColumnOptions() {
        List<Object> out = new List<Object>();
        for (Schema.FieldSetMember m : columnMembers()) {
            out.add(new Map<String, Object>{
                'path' => m.getFieldPath(),
                'label' => m.getLabel(),
                'type' => String.valueOf(m.getType()).toLowerCase()
            });
        }
        return System.JSON.serialize(out);
    }

    /**
     * Values of the chosen field set fields for the given Contacts. Only field set members are queried, in user mode.
     * Returns { contactId: { path: text } }; dates come back as yyyy-MM-dd, booleans as Yes or No.
     */
    @AuraEnabled
    public static String getColumnValues(String contactIdsJson, String pathsJson) {
        Map<String, Object> out = new Map<String, Object>();
        List<Id> ids = contactIdList(contactIdsJson, COLUMN_MAX_CONTACTS);
        Set<String> wanted = new Set<String>();
        try {
            for (Object o : (List<Object>) System.JSON.deserializeUntyped(String.isBlank(pathsJson) ? '[]' : pathsJson)) {
                if (o != null) wanted.add(String.valueOf(o).toLowerCase());
            }
        } catch (Exception e) {
            throw fail('pathsJson must be a JSON list of field paths.');
        }
        if (ids.isEmpty() || wanted.isEmpty()) return System.JSON.serialize(out);

        Map<String, Schema.FieldSetMember> members = new Map<String, Schema.FieldSetMember>();
        for (Schema.FieldSetMember m : columnMembers()) {
            if (wanted.contains(m.getFieldPath().toLowerCase())) members.put(m.getFieldPath(), m);
        }
        if (members.isEmpty()) return System.JSON.serialize(out);

        List<String> selectFields = new List<String>{ 'Id' };
        for (String path : members.keySet()) if (path.toLowerCase() != 'id') selectFields.add(path);
        List<SObject> recs;
        try {
            recs = Database.queryWithBinds(
                'SELECT ' + String.join(selectFields, ', ') + ' FROM Contact WHERE Id IN :ids',
                new Map<String, Object>{ 'ids' => ids },
                AccessLevel.USER_MODE
            );
        } catch (Exception e) {
            throw fail('Could not read the column fields. ' + e.getMessage());
        }
        for (SObject rec : recs) {
            Map<String, Object> vals = new Map<String, Object>();
            for (Schema.FieldSetMember m : members.values()) {
                String text = columnText(fieldValue(rec, m.getFieldPath()), m.getType());
                if (text != null) vals.put(m.getFieldPath(), text);
            }
            out.put(String.valueOf(rec.Id), vals);
        }
        return System.JSON.serialize(out);
    }

    /** The field set members this user can read (the first field of a relationship path is checked). */
    @TestVisible
    private static List<Schema.FieldSetMember> columnMembers() {
        List<Schema.FieldSetMember> out = new List<Schema.FieldSetMember>();
        Schema.FieldSet fs = Schema.SObjectType.Contact.fieldSets.getMap().get(COLUMN_FIELD_SET.toLowerCase());
        if (fs == null) return out;
        Map<String, Schema.SObjectField> fm = Schema.SObjectType.Contact.fields.getMap();
        for (Schema.FieldSetMember m : fs.getFields()) {
            String path = m.getFieldPath();
            String first = path.substringBefore('.');
            if (path.contains('.')) {
                first = first.endsWithIgnoreCase('__r') ? first.removeEndIgnoreCase('__r') + '__c' : first + 'Id';
            }
            Schema.SObjectField f = fm.get(first.toLowerCase());
            if (f != null && f.getDescribe().isAccessible()) out.add(m);
        }
        return out;
    }

    /** Value at a field path such as Owner.Name; null when a relationship on the way is empty. */
    private static Object fieldValue(SObject rec, String path) {
        List<String> parts = path.split('\\.');
        SObject cur = rec;
        for (Integer i = 0; i < parts.size() - 1; i++) {
            cur = cur.getSObject(parts[i]);
            if (cur == null) return null;
        }
        return cur.get(parts[parts.size() - 1]);
    }

    @TestVisible
    private static String columnText(Object v, Schema.DisplayType t) {
        if (v == null) return null;
        if (v instanceof Boolean) return (Boolean) v ? 'Yes' : 'No';
        if (v instanceof Date) return String.valueOf((Date) v);
        if (v instanceof Datetime) return ((Datetime) v).format('yyyy-MM-dd');
        String s = String.valueOf(v).trim();
        if (t == Schema.DisplayType.TEXTAREA) s = s.stripHtmlTags().normalizeSpace();
        return String.isBlank(s) ? null : s.abbreviate(255);
    }

    private static AuraHandledException fail(String msg) {
        AuraHandledException e = new AuraHandledException(msg);
        e.setMessage(msg);
        return e;
    }
}
