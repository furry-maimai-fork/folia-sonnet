import { createHash } from 'node:crypto';

// scripts/automixModelManifest.mjs
// 手机端原生推理的两个 ONNX 权重：文件名、字节数、SHA-256 与镜像顺序只在这里写一份。
// Android 的 fetchAndroidModels.mjs 与 iOS 的 fetchIosModels.mjs 都读它，免得两边清单漂移。

/** 与 Android 的 AutomixModels.kt / iOS 的 FoliaAutomixModelStore.swift 的 ENTRIES 一一对应。 */
/*
 * 2026-11 起只有两个：节拍（beat_this）和四轨分离（scnet）。
 *
 * htdemucs 已经整条链路删掉了（Kotlin 侧没有 Runner、Web 侧没有槽位），这里也必须一起删。
 * 留着它的后果不是「多一个文件」：assets/models/ 下的文件会原样打进 APK，
 * 那份 108MB 的旧权重会安安静静地躺在包里，谁也不报错，只是安装包大一倍。
 */
export const AUTOMIX_MODELS = [
    {
        file: 'beat_this.onnx',
        bytes: 83077778,
        sha256: 'c5c1466e08abdb03fdeb50668a06f244b787d564c212490482231a9cfbe9ccbd',
        from: 'mirror',
    },
    {
        /*
         * 从 SCNet 官方权重（starrytong/SCNet, MIT）导出的 ONNX，int8 量化后 12.9MB。
         *
         * 它不能靠「去上游下载」得到 —— 导出要 torch + 量化校准 —— 所以这份成品
         * 放在自家仓库里（yue784/folia-models），下面 MIRRORS 的第三条能取到。
         * 大小与 sha256 照样校验：镜像上换了文件、或哪天真被同名文件顶掉，都在这里挡住。
         */
        file: 'scnet.int8.onnx',
        bytes: 12900277,
        sha256: '98228931494151762a1c4ab1ec7899a894b1f81fd4a509921a9d2f9bacc50845',
        from: 'mirror',
    },
];

/*
 * 镜像顺序：先 hf-mirror（国内可达），再 huggingface 原站。
 *
 * 这两个文件在 models-v1 之后就不再是「当前版本」的权重了，但一直留在镜像上给旧版本用
 * （shared/modelManifest.json 的注释里写着），所以这里能取到。
 */
export const MODEL_MIRRORS = [
    'https://hf-mirror.com/HUAI4236/folia-models/resolve/main/{file}',
    'https://huggingface.co/HUAI4236/folia-models/resolve/main/{file}',
    /*
     * 自家仓库，放那些「下载不到、只能自己导出」的成品（目前是 scnet）。
     * 排在最后：前面两个是原站镜像，取不到才来这里，别让 GitHub 的出口拖慢国内构建。
     */
    'https://raw.githubusercontent.com/yue784/folia-models/main/{file}',
];

export const sha256Of = (buffer) => createHash('sha256').update(buffer).digest('hex');

/** 大小和 sha256 都对上，才算拿到了真正的权重。 */
export const isVerifiedModel = (buffer, model) => (
    buffer.length === model.bytes && sha256Of(buffer) === model.sha256
);
