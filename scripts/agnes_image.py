#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Agnes AI 图片生成 CLI (agnes-image-2.5-flash)

OpenAI 兼容接口, 双站点:
  - 国内站 cn:   POST https://api.agnes-ai.cn/v1/images/generations      (key: .env AGNES_API_KEY)
  - 国际站 intl: POST https://apihub.agnes-ai.com/v1/images/generations  (key: .env AGNES_API_KEY_INTL)
API Key 默认从 .env 对应站点变量读取 (可用 --api-key 覆盖)。两站 Key 不通用。

支持: 文生图 / 图生图(单图) / 多图合成。
尺寸档位: 仅 1K / 2K (3K、4K 一律拒绝, 见 docs 白名单与 RPM 限制)。
超时建议 60-360s, 本脚本 --timeout 默认 300s。
"""
import argparse
import base64
import json
import os
import sys
import time

try:
    import requests
except ImportError:
    sys.exit("缺少 requests 库: pip install requests")

API_BASES = {
    "cn": "https://api.agnes-ai.cn/v1/images/generations",
    "intl": "https://apihub.agnes-ai.com/v1/images/generations",
}
MODEL = "agnes-image-2.5-flash"

# 可用的尺寸档位与 ratio (1K/2K 白名单; 3K/4K 禁用)
ALLOWED_SIZES = ("1K", "2K")
ALLOWED_RATIOS = ("1:1", "3:4", "4:3", "16:9", "9:16", "2:3", "3:2", "21:9")

# 2K+16:9 为 2624x1472 / 2K+1:1 为 2048x2048 —— 表见 SKILL.md
# 非原生精确尺寸(如 2560x1440)会被服务标准化, 需生成 2K+16:9 后自行缩放。

# 1K / 2K 输出像素对照 (仅作尺寸换算参考, 生成用档位+ratio)
PIXEL_TABLE = {
    "1K": {"1:1": "1024x1024", "3:4": "864x1152", "4:3": "1152x864", "16:9": "1312x736",
           "9:16": "736x1312", "2:3": "832x1248", "3:2": "1248x832", "21:9": "1568x672"},
    "2K": {"1:1": "2048x2048", "3:4": "1728x2304", "4:3": "2304x1728", "16:9": "2624x1472",
           "9:16": "1472x2624", "2:3": "1664x2496", "3:2": "2496x1664", "21:9": "3136x1344"},
}


def load_key(explicit=None, station="cn"):
    if explicit:
        return explicit
    env_var = "AGNES_API_KEY_INTL" if station == "intl" else "AGNES_API_KEY"
    key = os.environ.get(env_var)
    if key:
        return key
    # 兜底: 项目根目录或用户目录下的 .env
    for env_path in (
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".env"),
        os.path.expanduser("~/.env"),
    ):
        try:
            with open(env_path, encoding="utf-8") as f:
                for line in f:
                    line = line.strip()
                    if line.startswith(env_var + "="):
                        v = line.split("=", 1)[1].strip()
                        if " #" in v:
                            v = v.split(" #", 1)[0].strip()
                        return v
        except OSError:
            continue
    raise SystemExit(f"未找到 {env_var}: 请放入 .env 或设置环境变量 {env_var}")


def file_to_data_uri(path):
    with open(path, "rb") as f:
        b64 = base64.b64encode(f.read()).decode()
    ext = os.path.splitext(path)[1].lower().lstrip(".")
    if ext in ("jpg",):
        ext = "jpeg"
    if ext not in ("png", "jpeg", "webp", "gif"):
        ext = "png"
    return f"data:image/{ext};base64,{b64}"


def encode_images(paths):
    """本地图片路径转 Data URI 数组 (公共 URL 原样透传)。"""
    out = []
    for p in paths:
        if p.startswith(("http://", "https://", "data:")):
            out.append(p)
        else:
            out.append(file_to_data_uri(p))
    return out


def generate(prompt, size="1K", ratio="1:1", model=MODEL, reference_images=None,
             return_base64=False, api_key=None, timeout=300, out=None, verbose=True,
             station="cn"):
    """调用 Agnes 图片生成。station: 'cn'(默认国内站 api.agnes-ai.cn) / 'intl'(国际站 apihub.agnes-ai.com)。
    返回响应 dict; out 指定时把图片写到本地文件并返回 (out, data)。"""
    if size not in ALLOWED_SIZES:
        raise SystemExit(f"❌ 禁止使用尺寸档位 {size}: Agnes 仅允许 1K / 2K (3K/4K 受平台 RPM 严限禁用)")
    if ratio not in ALLOWED_RATIOS:
        raise SystemExit(f"❌ 不支持的 ratio {ratio}: 可选 {ALLOWED_RATIOS}")
    if station not in API_BASES:
        raise SystemExit(f"❌ 未知站点 {station}: 可选 cn / intl")

    key = load_key(api_key, station)
    payload = {
        "model": model,
        "prompt": prompt,
        "size": size,
        "ratio": ratio,
        "extra_body": {"response_format": "b64_json" if return_base64 else "url"},
    }
    if reference_images:
        payload["extra_body"]["image"] = encode_images(reference_images)

    if verbose:
        print(f"[Agnes {station}] model={model} size={size} ratio={ratio} 参考图={len(reference_images or [])} "
              f"实际像素≈{PIXEL_TABLE.get(size, {}).get(ratio, '?')}")
    try:
        r = requests.post(API_BASES[station], json=payload,
                          headers={"Authorization": f"Bearer {key}"}, timeout=timeout)
    except requests.exceptions.RequestException as e:
        sys.exit(f"❌ 网络错误: {e} (生成可能需数秒-数十秒, 可加 --timeout 360)")
    if r.status_code != 200:
        sys.exit(f"❌ HTTP {r.status_code}: {r.text[:500]}")
    resp = r.json()

    try:
        item = resp["data"][0]
        data = item.get("url") or item.get("b64_json")
    except (KeyError, IndexError):
        sys.exit(f"❌ 响应无 data[0]: {json.dumps(resp, ensure_ascii=False)[:500]}")
    if not data:
        sys.exit(f"❌ data[0] 为空 url/b64: {json.dumps(resp, ensure_ascii=False)[:500]}")

    if not out:
        return resp
    if item.get("url"):
        rr = requests.get(data, timeout=timeout)
        rr.raise_for_status()
        with open(out, "wb") as f:
            f.write(rr.content)
    else:
        with open(out, "wb") as f:
            f.write(base64.b64decode(data))
    if verbose:
        print(f"✅ 已保存: {out}")
    return resp


def main():
    p = argparse.ArgumentParser(description="Agnes AI 图片生成 (agnes-image-2.5-flash, 仅 1K/2K)")
    p.add_argument("--prompt", required=True, help="图片生成提示词")
    p.add_argument("--size", default="1K", help="尺寸档位: 1K / 2K (默认 1K; 3K/4K 禁用)")
    p.add_argument("--ratio", default="1:1", help="宽高比: 1:1 3:4 4:3 16:9 9:16 2:3 3:2 21:9 (默认 1:1)")
    p.add_argument("--image", action="append", default=[], help="参考图路径或URL (可多次, 图生图/多图合成)")
    p.add_argument("--output", required=True, help="输出图片保存路径")
    p.add_argument("--model", default=MODEL, help="模型名 (默认 agnes-image-2.5-flash)")
    p.add_argument("--api-key", default=None, help="API Key (默认读 .env 对应站点的 key)")
    p.add_argument("--station", default="cn", choices=["cn", "intl"],
                   help="站点: cn=国内站 api.agnes-ai.cn (默认) / intl=国际站 apihub.agnes-ai.com")
    p.add_argument("--timeout", type=int, default=300, help="请求超时秒 (默认 300)")
    p.add_argument("--show-table", action="store_true", help="打印 1K/2K 各 ratio 实际像素表后退出")
    a = p.parse_args()

    if a.show_table:
        print("Agnes 可用输出像素 (档位 x ratio):")
        for sz in ("1K", "2K"):
            for r, px in PIXEL_TABLE[sz].items():
                print(f"  {sz:>2} {r:>5} -> {px}")
        print("\n仅允许 1K / 2K。3K / 4K 禁止使用。")
        return

    generate(a.prompt, size=a.size, ratio=a.ratio, model=a.model,
             reference_images=a.image or None, api_key=a.api_key,
             timeout=a.timeout, out=a.output, station=a.station)


if __name__ == "__main__":
    main()
