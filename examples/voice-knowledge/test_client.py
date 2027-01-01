import base64, tempfile, unittest
from urllib.error import HTTPError
from pathlib import Path
from types import SimpleNamespace
from client import Client, AnswerError, final_answer, Conversation

class FakeClient(Client):
    def __init__(self, change=False, score=1): self.revision='r1';self.change=change;self.score=score;self.llm_calls=0
    def source(self,id): return {'id':id,'revision':self.revision,'text':'Synthetic fact','title':'Synthetic'}
    def call(self,path,body=None):
        if path.endswith('/transcribe'):return {'text':'What is the fact?'}
        if path=='/v1/embeddings':return {'data':[{'embedding':[1,0]} for _ in body['input']]}
        if path=='/v1/rerank':return {'results':[{'index':0,'relevance_score':self.score}]}
        if '/wiki/' in path:return {'revision':'r1','stale':False,'markdown':'Synthetic fact'}
        if path=='/v1/chat/completions':
            self.llm_calls+=1
            if self.change:self.revision='r2'
            return {'choices':[{'message':{'content':'Synthetic fact [source@r1]'}}]}
        if path.endswith('/synthesize'):return {'audio':base64.b64encode(b'fixture').decode()}
        raise AssertionError('Unexpected API')

class ClientTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();root=Path(self.temp.name);(root/'input.wav').write_bytes(b'fixture')
        self.args=SimpleNamespace(audio=str(root/'input.wav'),output=str(root/'out.wav'),mode='rag',language='en',stt_model='stt',tts_model='tts',voice='F1',embedding_model='embed',rerank_model='rank',source=['source'],graph_start=None,llm_model='llm')
    def tearDown(self):self.temp.cleanup()
    def test_version_change_discards_answer_and_audio(self):
        with self.assertRaisesRegex(ValueError,'stale_evidence'):FakeClient(change=True).run(self.args)
        self.assertFalse(Path(self.args.output).exists())
    def test_deletion_after_generation_discards_answer(self):
        class Deleted(FakeClient):
            def source(self, id):
                if self.llm_calls: raise HTTPError('fixture',404,'not found',{},None)
                return super().source(id)
        with self.assertRaises(HTTPError) as raised: Deleted().run(self.args)
        raised.exception.close()
        self.assertFalse(Path(self.args.output).exists())
    def test_change_during_synthesis_discards_late_audio(self):
        class Changed(FakeClient):
            def call(self,path,body=None):
                result=super().call(path,body)
                if path.endswith('/synthesize'):self.revision='r2'
                return result
        with self.assertRaisesRegex(ValueError,'stale_evidence'): Changed().run(self.args)
        self.assertFalse(Path(self.args.output).exists())
    def test_empty_answer_reports_only_bounded_status(self):
        for content in ('', None, []):
            response={'choices':[{'message':{'content':content,'reasoning_content':'private provider text'},'finish_reason':'length'}], 'usage':{'prompt_tokens':50,'completion_tokens':1024,'private':'secret'}}
            with self.assertRaises(AnswerError) as raised:final_answer(response)
            self.assertEqual(raised.exception.details,{'error':'empty_answer','finish_reason':'length','prompt_tokens':50,'completion_tokens':1024})
    def test_truncated_or_empty_generation_never_synthesizes(self):
        for content in ('', 'Incomplete answer'):
            class Incomplete(FakeClient):
                def call(self,path,body=None):
                    if path=='/v1/chat/completions':
                        return {'choices':[{'message':{'content':content},'finish_reason':'length'}]}
                    if path.endswith('/synthesize'):raise AssertionError('Must not synthesize')
                    return super().call(path,body)
            with self.assertRaises(AnswerError):Incomplete().run(self.args)
            self.assertFalse(Path(self.args.output).exists())
    def test_explicit_output_budget_is_sent_without_retry(self):
        class Budget(FakeClient):
            def call(self,path,body=None):
                if path=='/v1/chat/completions':self.budget=body['max_tokens']
                return super().call(path,body)
        self.args.max_tokens=4096;c=Budget();c.run(self.args)
        self.assertEqual(c.budget,4096);self.assertEqual(c.llm_calls,1)
    def test_history_discards_changed_turn_and_dependent_followups(self):
        c=FakeClient();history=Conversation()
        history.append('q1','a1',{'source':'r1'})
        history.append('q2','a2',{})
        self.assertEqual(len(history.current(c)),4)
        c.revision='r2'
        self.assertEqual(history.current(c),[])
        self.assertEqual(history.turns,[])
    def test_history_discards_deleted_source(self):
        class Deleted(FakeClient):
            def verify(self,versions):raise ValueError('deleted')
        history=Conversation();history.append('q','a',{'source':'r1'})
        self.assertEqual(history.current(Deleted()),[])
    def test_no_evidence_avoids_llm(self):
        c=FakeClient(score=0.01);r=c.run(self.args)
        self.assertEqual(c.llm_calls,0);self.assertIn('could not find evidence',r['answer'])
    def test_echo_preserves_recognized_words(self):
        self.args.mode='echo';r=FakeClient().run(self.args)
        self.assertEqual(r['transcript'],r['answer'])
    def test_grounded_result_records_versions(self):
        c=FakeClient();r=c.run(self.args)
        self.assertEqual(c.llm_calls,1);self.assertEqual(r['versions'],{'source':'r1'})
if __name__=='__main__':unittest.main()
