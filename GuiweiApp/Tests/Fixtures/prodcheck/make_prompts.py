# 按 Swift LocalLLM.describe() 的真实形状拼提示词（assistant 后无换行 = 生产；--nl 加换行 = 09-19 harness 形状）
import json, sys
SYS = "你是文件信息提取助手。只输出答案本身（公司名/标题/主题等真实内容），绝不解释、绝不复述或改写问题里的话。答案语言跟随内容语言：内容是中文就用中文（除英文专有名外不要翻成英文），内容是英文就用英文、不要翻成中文；判断不了时用中文。"
src, dst = sys.argv[1], sys.argv[2]; nl = "--nl" in sys.argv
rows = [json.loads(l) for l in open(src)]
p = lambda r: f"<|im_start|>system\n{SYS}<|im_end|>\n<|im_start|>user\n{r['instruction']}\n内容片段：\n{r['text'][:500]}<|im_end|>\n<|im_start|>assistant" + ("\n" if nl else "")
open(dst, "w").write("\x01".join(p(r) for r in rows))
