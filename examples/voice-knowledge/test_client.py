import base64, tempfile, unittest
from urllib.error import HTTPError
from pathlib import Path
from types import SimpleNamespace
from client import Client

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
