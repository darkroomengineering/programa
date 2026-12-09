'use strict';

(() => {
  const UNIT_TO_MM = {
    micron: 0.001,
    millimeter: 1,
    centimeter: 10,
    meter: 1000,
    inch: 25.4,
    foot: 304.8,
  };

  const DEFAULT_MATERIAL = {
    baseColorFactor: [0.88, 0.90, 0.94, 1.0],
    metallicFactor: 0.05,
    roughnessFactor: 0.52,
  };

  const CAMERA_PRESETS = {
    iso: '45deg 60deg auto',
    top: '0deg 0deg auto',
    bottom: '0deg 180deg auto',
    front: '0deg 90deg auto',
    back: '180deg 90deg auto',
    left: '-90deg 90deg auto',
    right: '90deg 90deg auto',
    reset: '45deg 65deg auto',
  };

  function computeFaceNormal(x0, y0, z0, x1, y1, z1, x2, y2, z2) {
    const ux = x1 - x0;
    const uy = y1 - y0;
    const uz = z1 - z0;
    const vx = x2 - x0;
    const vy = y2 - y0;
    const vz = z2 - z0;
    const nx = uy * vz - uz * vy;
    const ny = uz * vx - ux * vz;
    const nz = ux * vy - uy * vx;
    const len = Math.hypot(nx, ny, nz);
    if (len > 1e-12) {
      return [nx / len, ny / len, nz / len];
    }
    return [0, 0, 1];
  }

  function buildGLB(positions, normals, options = {}) {
    if (!(positions instanceof Float32Array) || positions.length === 0 || positions.length % 3 !== 0) {
      throw new Error('Invalid positions buffer for GLB generation');
    }
    if (!(normals instanceof Float32Array) || normals.length !== positions.length) {
      throw new Error('Invalid normals buffer for GLB generation');
    }

    let posOut = positions;
    let normOut = normals;
    let mode = 4; // TRIANGLES

    if (options.wireframe) {
      mode = 1; // LINES
      const triCount = Math.floor(positions.length / 9);
      posOut = new Float32Array(triCount * 18);
      normOut = new Float32Array(triCount * 18);
      for (let t = 0; t < triCount; t++) {
        const src = t * 9;
        const dst = t * 18;
        // Edge v0-v1
        posOut.set(positions.subarray(src, src + 6), dst);
        normOut.set(normals.subarray(src, src + 6), dst);
        // Edge v1-v2
        posOut.set(positions.subarray(src + 3, src + 9), dst + 6);
        normOut.set(normals.subarray(src + 3, src + 9), dst + 6);
        // Edge v2-v0
        posOut.set(positions.subarray(src + 6, src + 9), dst + 12);
        posOut.set(positions.subarray(src, src + 3), dst + 15);
        normOut.set(normals.subarray(src + 6, src + 9), dst + 12);
        normOut.set(normals.subarray(src, src + 3), dst + 15);
      }
    }

    const vertexCount = posOut.length / 3;
    let minX = Infinity;
    let minY = Infinity;
    let minZ = Infinity;
    let maxX = -Infinity;
    let maxY = -Infinity;
    let maxZ = -Infinity;

    for (let i = 0; i < posOut.length; i += 3) {
      const x = posOut[i];
      const y = posOut[i + 1];
      const z = posOut[i + 2];
      if (x < minX) minX = x;
      if (y < minY) minY = y;
      if (z < minZ) minZ = z;
      if (x > maxX) maxX = x;
      if (y > maxY) maxY = y;
      if (z > maxZ) maxZ = z;
    }

    const posBytes = new Uint8Array(posOut.buffer, posOut.byteOffset, posOut.byteLength);
    const normBytes = new Uint8Array(normOut.buffer, normOut.byteOffset, normOut.byteLength);
    const binByteLength = posBytes.byteLength + normBytes.byteLength;
    const binPaddedLength = (binByteLength + 3) & ~3;

    const gltf = {
      asset: {
        version: '2.0',
        generator: 'programa-model-viewer',
      },
      scene: 0,
      scenes: [{ nodes: [0] }],
      nodes: [{ mesh: 0 }],
      meshes: [
        {
          primitives: [
            {
              attributes: {
                POSITION: 0,
                NORMAL: 1,
              },
              mode,
              material: 0,
            },
          ],
        },
      ],
      materials: [
        {
          pbrMetallicRoughness: {
            baseColorFactor: options.baseColorFactor || DEFAULT_MATERIAL.baseColorFactor,
            metallicFactor:
              typeof options.metallicFactor === 'number'
                ? options.metallicFactor
                : DEFAULT_MATERIAL.metallicFactor,
            roughnessFactor:
              typeof options.roughnessFactor === 'number'
                ? options.roughnessFactor
                : DEFAULT_MATERIAL.roughnessFactor,
          },
          doubleSided: true,
        },
      ],
      buffers: [{ byteLength: binByteLength }],
      bufferViews: [
        {
          buffer: 0,
          byteOffset: 0,
          byteLength: posBytes.byteLength,
          target: 34962,
        },
        {
          buffer: 0,
          byteOffset: posBytes.byteLength,
          byteLength: normBytes.byteLength,
          target: 34962,
        },
      ],
      accessors: [
        {
          bufferView: 0,
          componentType: 5126,
          count: vertexCount,
          type: 'VEC3',
          min: [minX, minY, minZ],
          max: [maxX, maxY, maxZ],
        },
        {
          bufferView: 1,
          componentType: 5126,
          count: vertexCount,
          type: 'VEC3',
        },
      ],
    };

    const jsonBytes = new TextEncoder().encode(JSON.stringify(gltf));
    const jsonPaddedLength = (jsonBytes.byteLength + 3) & ~3;
    const totalLength = 12 + 8 + jsonPaddedLength + 8 + binPaddedLength;

    const out = new Uint8Array(totalLength);
    const view = new DataView(out.buffer);

    // 12-byte GLB header: magic "glTF", version 2, total byte length
    view.setUint32(0, 0x46546c67, true);
    view.setUint32(4, 2, true);
    view.setUint32(8, totalLength, true);

    // JSON chunk
    view.setUint32(12, jsonPaddedLength, true);
    view.setUint32(16, 0x4e4f534a, true);
    out.set(jsonBytes, 20);
    for (let i = jsonBytes.byteLength; i < jsonPaddedLength; i++) {
      out[20 + i] = 0x20;
    }

    // BIN chunk (Uint8Array is already zero-initialized for 4-byte padding)
    const binChunkOffset = 20 + jsonPaddedLength;
    view.setUint32(binChunkOffset, binPaddedLength, true);
    view.setUint32(binChunkOffset + 4, 0x004e4942, true);
    out.set(posBytes, binChunkOffset + 8);
    out.set(normBytes, binChunkOffset + 8 + posBytes.byteLength);

    return out;
  }

  function finalizeMesh(rawPositions, rawNormals, options = {}) {
    const zUp = Boolean(options.zUp);
    const unitScale = typeof options.unitScaleToMm === 'number' ? options.unitScaleToMm : 1;
    const triangles = rawPositions.length / 9;
    if (triangles === 0) {
      throw new Error('Model contains no triangles');
    }

    let minX = Infinity;
    let minY = Infinity;
    let minZ = Infinity;
    let maxX = -Infinity;
    let maxY = -Infinity;
    let maxZ = -Infinity;

    for (let i = 0; i < rawPositions.length; i += 3) {
      const x = rawPositions[i] * unitScale;
      const y = rawPositions[i + 1] * unitScale;
      const z = rawPositions[i + 2] * unitScale;
      if (x < minX) minX = x;
      if (y < minY) minY = y;
      if (z < minZ) minZ = z;
      if (x > maxX) maxX = x;
      if (y > maxY) maxY = y;
      if (z > maxZ) maxZ = z;
    }

    const sizeX = maxX - minX;
    const sizeY = maxY - minY;
    const sizeZ = maxZ - minZ;

    // Signed volume in mm^3, shifted to (minX, minY, minZ) for numerical precision
    let signedVol6 = 0;
    for (let i = 0; i < rawPositions.length; i += 9) {
      const ax = rawPositions[i] * unitScale - minX;
      const ay = rawPositions[i + 1] * unitScale - minY;
      const az = rawPositions[i + 2] * unitScale - minZ;
      const bx = rawPositions[i + 3] * unitScale - minX;
      const by = rawPositions[i + 4] * unitScale - minY;
      const bz = rawPositions[i + 5] * unitScale - minZ;
      const cx = rawPositions[i + 6] * unitScale - minX;
      const cy = rawPositions[i + 7] * unitScale - minY;
      const cz = rawPositions[i + 8] * unitScale - minZ;
      signedVol6 +=
        ax * (by * cz - bz * cy) +
        ay * (bz * cx - bx * cz) +
        az * (bx * cy - by * cx);
    }
    const volumeCm3 = Math.abs(signedVol6 / 6) / 1000;

    // Convert to glTF Y-up meters, centered on X/Z=0 and resting on Y=0
    const positions = new Float32Array(rawPositions.length);
    const normals = new Float32Array(rawNormals.length);
    const mmToM = 0.001;

    if (zUp) {
      const centerX = (minX + maxX) * 0.5;
      const centerY = (minY + maxY) * 0.5;
      const baseZ = minZ;
      for (let i = 0; i < rawPositions.length; i += 3) {
        const x = rawPositions[i] * unitScale - centerX;
        const y = rawPositions[i + 1] * unitScale - centerY;
        const z = rawPositions[i + 2] * unitScale - baseZ;
        // Z-up (x, y, z) -> glTF Y-up (x, z, -y) preserves right-handed winding
        positions[i] = x * mmToM;
        positions[i + 1] = z * mmToM;
        positions[i + 2] = -y * mmToM;

        const nx = rawNormals[i];
        const ny = rawNormals[i + 1];
        const nz = rawNormals[i + 2];
        normals[i] = nx;
        normals[i + 1] = nz;
        normals[i + 2] = -ny;
      }
    } else {
      const centerX = (minX + maxX) * 0.5;
      const baseY = minY;
      const centerZ = (minZ + maxZ) * 0.5;
      for (let i = 0; i < rawPositions.length; i += 3) {
        positions[i] = (rawPositions[i] * unitScale - centerX) * mmToM;
        positions[i + 1] = (rawPositions[i + 1] * unitScale - baseY) * mmToM;
        positions[i + 2] = (rawPositions[i + 2] * unitScale - centerZ) * mmToM;

        normals[i] = rawNormals[i];
        normals[i + 1] = rawNormals[i + 1];
        normals[i + 2] = rawNormals[i + 2];
      }
    }

    const glb = buildGLB(positions, normals, options);
    return {
      glb,
      sizeX,
      sizeY,
      sizeZ,
      unit: 'mm',
      triangles,
      volumeCm3,
    };
  }

  function parseBinarySTL(buffer) {
    const view = new DataView(buffer);
    const triCount = view.getUint32(80, true);
    if (triCount === 0 || 84 + triCount * 50 > buffer.byteLength) {
      throw new Error('Invalid binary STL triangle count');
    }

    const positions = new Float32Array(triCount * 9);
    const normals = new Float32Array(triCount * 9);

    for (let i = 0; i < triCount; i++) {
      const off = 84 + i * 50;
      let nx = view.getFloat32(off, true);
      let ny = view.getFloat32(off + 4, true);
      let nz = view.getFloat32(off + 8, true);

      const x0 = view.getFloat32(off + 12, true);
      const y0 = view.getFloat32(off + 16, true);
      const z0 = view.getFloat32(off + 20, true);

      const x1 = view.getFloat32(off + 24, true);
      const y1 = view.getFloat32(off + 28, true);
      const z1 = view.getFloat32(off + 32, true);

      const x2 = view.getFloat32(off + 36, true);
      const y2 = view.getFloat32(off + 40, true);
      const z2 = view.getFloat32(off + 44, true);

      const nLen = Math.hypot(nx, ny, nz);
      if (nLen > 1e-12 && Number.isFinite(nLen)) {
        nx /= nLen;
        ny /= nLen;
        nz /= nLen;
      } else {
        [nx, ny, nz] = computeFaceNormal(x0, y0, z0, x1, y1, z1, x2, y2, z2);
      }

      const dst = i * 9;
      positions[dst] = x0;
      positions[dst + 1] = y0;
      positions[dst + 2] = z0;
      positions[dst + 3] = x1;
      positions[dst + 4] = y1;
      positions[dst + 5] = z1;
      positions[dst + 6] = x2;
      positions[dst + 7] = y2;
      positions[dst + 8] = z2;

      for (let v = 0; v < 9; v += 3) {
        normals[dst + v] = nx;
        normals[dst + v + 1] = ny;
        normals[dst + v + 2] = nz;
      }
    }

    return finalizeMesh(positions, normals, { zUp: true, unitScaleToMm: 1 });
  }

  function parseASCIISTL(text) {
    const posList = [];
    const normList = [];
    const lines = text.split(/\r?\n/);

    let currentNormal = null;
    let facetVerts = [];

    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].trim();
      if (line.length === 0) continue;

      if (line.startsWith('facet')) {
        const parts = line.split(/\s+/);
        if (parts.length >= 5 && parts[1] === 'normal') {
          const nx = parseFloat(parts[2]);
          const ny = parseFloat(parts[3]);
          const nz = parseFloat(parts[4]);
          const len = Math.hypot(nx, ny, nz);
          currentNormal = len > 1e-12 && Number.isFinite(len) ? [nx / len, ny / len, nz / len] : null;
        } else {
          currentNormal = null;
        }
        facetVerts = [];
      } else if (line.startsWith('vertex')) {
        const parts = line.split(/\s+/);
        if (parts.length >= 4) {
          const x = parseFloat(parts[1]);
          const y = parseFloat(parts[2]);
          const z = parseFloat(parts[3]);
          if (Number.isFinite(x) && Number.isFinite(y) && Number.isFinite(z)) {
            facetVerts.push(x, y, z);
          }
        }
      } else if (line.startsWith('endfacet')) {
        if (facetVerts.length >= 9) {
          const [x0, y0, z0, x1, y1, z1, x2, y2, z2] = facetVerts;
          const [nx, ny, nz] =
            currentNormal || computeFaceNormal(x0, y0, z0, x1, y1, z1, x2, y2, z2);
          posList.push(x0, y0, z0, x1, y1, z1, x2, y2, z2);
          normList.push(nx, ny, nz, nx, ny, nz, nx, ny, nz);
        }
        facetVerts = [];
        currentNormal = null;
      }
    }

    if (posList.length === 0) {
      throw new Error('ASCII STL contains no valid facets');
    }

    return finalizeMesh(new Float32Array(posList), new Float32Array(normList), {
      zUp: true,
      unitScaleToMm: 1,
    });
  }

  function parseSTL(buffer) {
    const view = new DataView(buffer);
    // Binary STLs may start with "solid" in their 80-byte header; check exact binary length first.
    if (buffer.byteLength >= 84 && 84 + view.getUint32(80, true) * 50 === buffer.byteLength) {
      return parseBinarySTL(buffer);
    }

    const text = new TextDecoder('utf-8').decode(buffer);
    if (text.includes('facet') && text.includes('vertex')) {
      return parseASCIISTL(text);
    }

    if (buffer.byteLength >= 84) {
      const triCount = view.getUint32(80, true);
      if (triCount > 0 && 84 + triCount * 50 <= buffer.byteLength) {
        return parseBinarySTL(buffer);
      }
    }

    throw new Error('Unrecognized or empty STL file');
  }

  function parseOBJ(text) {
    const vertices = [];
    const posList = [];
    const normList = [];
    const lines = text.split(/\r?\n/);

    for (let i = 0; i < lines.length; i++) {
      const raw = lines[i].trim();
      if (raw.length === 0 || raw.charCodeAt(0) === 35 /* # */) continue;

      if (raw.startsWith('v ') || raw.startsWith('v\t')) {
        const parts = raw.split(/\s+/);
        if (parts.length >= 4) {
          const x = parseFloat(parts[1]);
          const y = parseFloat(parts[2]);
          const z = parseFloat(parts[3]);
          if (Number.isFinite(x) && Number.isFinite(y) && Number.isFinite(z)) {
            vertices.push(x, y, z);
          }
        }
      } else if (raw.startsWith('f ') || raw.startsWith('f\t')) {
        const parts = raw.split(/\s+/);
        const vertCount = vertices.length / 3;
        const faceIndices = [];

        for (let j = 1; j < parts.length; j++) {
          const token = parts[j];
          if (!token) continue;
          const slashIdx = token.indexOf('/');
          const vStr = slashIdx === -1 ? token : token.slice(0, slashIdx);
          const parsed = parseInt(vStr, 10);
          if (!Number.isInteger(parsed) || parsed === 0) continue;
          const idx = parsed < 0 ? vertCount + parsed : parsed - 1;
          if (idx >= 0 && idx < vertCount) {
            faceIndices.push(idx);
          }
        }

        if (faceIndices.length < 3) continue;
        const i0 = faceIndices[0] * 3;
        const x0 = vertices[i0];
        const y0 = vertices[i0 + 1];
        const z0 = vertices[i0 + 2];

        for (let k = 1; k < faceIndices.length - 1; k++) {
          const i1 = faceIndices[k] * 3;
          const i2 = faceIndices[k + 1] * 3;
          const x1 = vertices[i1];
          const y1 = vertices[i1 + 1];
          const z1 = vertices[i1 + 2];
          const x2 = vertices[i2];
          const y2 = vertices[i2 + 1];
          const z2 = vertices[i2 + 2];
          const [nx, ny, nz] = computeFaceNormal(x0, y0, z0, x1, y1, z1, x2, y2, z2);
          posList.push(x0, y0, z0, x1, y1, z1, x2, y2, z2);
          normList.push(nx, ny, nz, nx, ny, nz, nx, ny, nz);
        }
      }
    }

    if (posList.length === 0) {
      throw new Error('OBJ file contains no valid faces');
    }

    return finalizeMesh(new Float32Array(posList), new Float32Array(normList), {
      zUp: false,
      unitScaleToMm: 1,
    });
  }

  async function inflateRaw(compressedBytes) {
    if (typeof DecompressionStream === 'undefined') {
      throw new Error('DecompressionStream is unavailable for 3MF deflate decompression');
    }
    const stream = new Blob([compressedBytes])
      .stream()
      .pipeThrough(new DecompressionStream('deflate-raw'));
    const decompressed = await new Response(stream).arrayBuffer();
    return new Uint8Array(decompressed);
  }

  async function extract3MFModelXml(buffer) {
    const bytes = new Uint8Array(buffer);
    const view = new DataView(buffer);

    if (bytes.length < 22) {
      throw new Error('Invalid 3MF archive: file too small');
    }

    // Locate End of Central Directory (0x06054b50)
    const minEocd = Math.max(0, bytes.length - 65557);
    let eocdOffset = -1;
    for (let pos = bytes.length - 22; pos >= minEocd; pos--) {
      if (view.getUint32(pos, true) === 0x06054b50) {
        eocdOffset = pos;
        break;
      }
    }
    if (eocdOffset === -1) {
      throw new Error('Invalid 3MF archive: missing ZIP end of central directory');
    }

    const entryCount = view.getUint16(eocdOffset + 10, true);
    const cdOffset = view.getUint32(eocdOffset + 16, true);
    const decoder = new TextDecoder('utf-8');

    let primaryEntry = null;
    let fallbackEntry = null;
    let pos = cdOffset;

    for (let i = 0; i < entryCount; i++) {
      if (pos + 46 > bytes.length || view.getUint32(pos, true) !== 0x02014b50) {
        throw new Error('Invalid 3MF archive: corrupt central directory');
      }
      const method = view.getUint16(pos + 10, true);
      const compressedSize = view.getUint32(pos + 20, true);
      const nameLen = view.getUint16(pos + 28, true);
      const extraLen = view.getUint16(pos + 30, true);
      const commentLen = view.getUint16(pos + 32, true);
      const localHeaderOffset = view.getUint32(pos + 42, true);

      const name = decoder.decode(bytes.subarray(pos + 46, pos + 46 + nameLen));
      const lower = name.toLowerCase();
      const entry = { name, method, compressedSize, localHeaderOffset };

      if (lower === '3d/3dmodel.model') {
        primaryEntry = entry;
        break;
      }
      if (!fallbackEntry && lower.endsWith('.model')) {
        fallbackEntry = entry;
      }

      pos += 46 + nameLen + extraLen + commentLen;
    }

    const target = primaryEntry || fallbackEntry;
    if (!target) {
      throw new Error('Invalid 3MF archive: no .model entry found');
    }

    const lh = target.localHeaderOffset;
    if (lh + 30 > bytes.length || view.getUint32(lh, true) !== 0x04034b50) {
      throw new Error('Invalid 3MF archive: corrupt local file header');
    }
    const localNameLen = view.getUint16(lh + 26, true);
    const localExtraLen = view.getUint16(lh + 28, true);
    const dataStart = lh + 30 + localNameLen + localExtraLen;
    const dataEnd = dataStart + target.compressedSize;
    if (dataEnd > bytes.length) {
      throw new Error('Invalid 3MF archive: entry exceeds archive bounds');
    }

    const compressed = bytes.subarray(dataStart, dataEnd);
    let xmlBytes;
    if (target.method === 0) {
      xmlBytes = compressed;
    } else if (target.method === 8) {
      xmlBytes = await inflateRaw(compressed);
    } else {
      throw new Error(`Unsupported 3MF ZIP compression method: ${target.method}`);
    }

    return decoder.decode(xmlBytes);
  }

  async function parse3MF(buffer) {
    const xmlText = await extract3MFModelXml(buffer);
    const doc = new DOMParser().parseFromString(xmlText, 'application/xml');
    if (doc.getElementsByTagName('parsererror').length > 0) {
      throw new Error('Failed to parse 3MF model XML');
    }

    const modelEl =
      doc.getElementsByTagNameNS('*', 'model')[0] || doc.getElementsByTagName('model')[0];
    const unitAttr = (modelEl?.getAttribute('unit') || 'millimeter').toLowerCase();
    const unitScaleToMm = UNIT_TO_MM[unitAttr] ?? 1;

    let meshEls = doc.getElementsByTagNameNS('*', 'mesh');
    if (!meshEls || meshEls.length === 0) {
      meshEls = doc.getElementsByTagName('mesh');
    }

    const posList = [];
    const normList = [];

    for (let m = 0; m < meshEls.length; m++) {
      const meshEl = meshEls[m];
      let vertexEls = meshEl.getElementsByTagNameNS('*', 'vertex');
      if (!vertexEls || vertexEls.length === 0) {
        vertexEls = meshEl.getElementsByTagName('vertex');
      }
      let triEls = meshEl.getElementsByTagNameNS('*', 'triangle');
      if (!triEls || triEls.length === 0) {
        triEls = meshEl.getElementsByTagName('triangle');
      }

      const verts = new Float64Array(vertexEls.length * 3);
      for (let v = 0; v < vertexEls.length; v++) {
        const el = vertexEls[v];
        verts[v * 3] = parseFloat(el.getAttribute('x') || '0');
        verts[v * 3 + 1] = parseFloat(el.getAttribute('y') || '0');
        verts[v * 3 + 2] = parseFloat(el.getAttribute('z') || '0');
      }

      for (let t = 0; t < triEls.length; t++) {
        const el = triEls[t];
        const v1 = parseInt(el.getAttribute('v1') || '', 10);
        const v2 = parseInt(el.getAttribute('v2') || '', 10);
        const v3 = parseInt(el.getAttribute('v3') || '', 10);
        if (
          !Number.isInteger(v1) ||
          !Number.isInteger(v2) ||
          !Number.isInteger(v3) ||
          v1 < 0 ||
          v2 < 0 ||
          v3 < 0 ||
          v1 >= vertexEls.length ||
          v2 >= vertexEls.length ||
          v3 >= vertexEls.length
        ) {
          continue;
        }
        const x0 = verts[v1 * 3];
        const y0 = verts[v1 * 3 + 1];
        const z0 = verts[v1 * 3 + 2];
        const x1 = verts[v2 * 3];
        const y1 = verts[v2 * 3 + 1];
        const z1 = verts[v2 * 3 + 2];
        const x2 = verts[v3 * 3];
        const y2 = verts[v3 * 3 + 1];
        const z2 = verts[v3 * 3 + 2];
        const [nx, ny, nz] = computeFaceNormal(x0, y0, z0, x1, y1, z1, x2, y2, z2);
        posList.push(x0, y0, z0, x1, y1, z1, x2, y2, z2);
        normList.push(nx, ny, nz, nx, ny, nz, nx, ny, nz);
      }
    }

    if (posList.length === 0) {
      throw new Error('3MF model contains no valid triangles');
    }

    return finalizeMesh(new Float32Array(posList), new Float32Array(normList), {
      zUp: true,
      unitScaleToMm,
    });
  }

  // Export pure parser/packer utilities when loaded in Node for testing
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = {
      buildGLB,
      parseSTL,
      parseOBJ,
      parse3MF,
      extract3MFModelXml,
      finalizeMesh,
    };
  }

  if (typeof window === 'undefined' || typeof document === 'undefined') {
    return;
  }

  const viewer = document.getElementById('viewer');
  const statusEl = document.getElementById('status');

  const params = new URLSearchParams(window.location.search);
  const currentFormat = (params.get('format') || 'glb').toLowerCase();
  const initialRev = params.get('rev') || '0';

  let currentObjectUrl = null;
  let pendingMetrics = null;
  let pendingCameraRestore = null;
  let hasLoadedOnce = false;
  let loadToken = 0;

  function postToSwift(payload) {
    try {
      window.webkit?.messageHandlers?.programaModel?.postMessage(payload);
    } catch (_) {
      // Ignore bridge errors when running outside WKWebView
    }
  }

  function showStatus(text, isError = false) {
    if (!statusEl) return;
    statusEl.textContent = text;
    statusEl.classList.toggle('error', isError);
    statusEl.classList.remove('hidden');
  }

  function hideStatus() {
    if (!statusEl) return;
    statusEl.classList.add('hidden');
    statusEl.classList.remove('error');
  }

  function revokeCurrentObjectUrl() {
    if (currentObjectUrl) {
      URL.revokeObjectURL(currentObjectUrl);
      currentObjectUrl = null;
    }
  }

  function reportError(err) {
    const message = err instanceof Error ? err.message : String(err || 'Failed to load 3D model');
    showStatus(message, true);
    postToSwift({ type: 'error', message });
  }

  function buildModelUrl(format, rev) {
    const suffix = rev !== undefined && rev !== null && String(rev) !== ''
      ? `?rev=${encodeURIComponent(String(rev))}`
      : '';
    return `model.${format}${suffix}`;
  }

  async function loadModel(format, rev) {
    const token = ++loadToken;
    pendingMetrics = null;
    showStatus('Loading 3D model…', false);

    try {
      const url = buildModelUrl(format, rev);

      if (format === 'glb' || format === 'gltf') {
        revokeCurrentObjectUrl();
        viewer.src = url;
        return;
      }

      if (format !== 'stl' && format !== 'obj' && format !== '3mf') {
        throw new Error(`Unsupported 3D format: ${format}`);
      }

      const response = await fetch(url);
      if (!response.ok) {
        throw new Error(`Failed to fetch model (${response.status})`);
      }

      let parsed;
      if (format === 'stl') {
        const buffer = await response.arrayBuffer();
        parsed = parseSTL(buffer);
      } else if (format === 'obj') {
        const text = await response.text();
        parsed = parseOBJ(text);
      } else if (format === '3mf') {
        const buffer = await response.arrayBuffer();
        parsed = await parse3MF(buffer);
      }

      if (token !== loadToken) {
        return;
      }

      const blob = new Blob([parsed.glb], { type: 'model/gltf-binary' });
      const nextUrl = URL.createObjectURL(blob);
      revokeCurrentObjectUrl();
      currentObjectUrl = nextUrl;

      pendingMetrics = {
        format,
        sizeX: parsed.sizeX,
        sizeY: parsed.sizeY,
        sizeZ: parsed.sizeZ,
        unit: parsed.unit,
        triangles: parsed.triangles,
        volumeCm3: parsed.volumeCm3,
      };

      viewer.src = nextUrl;
    } catch (err) {
      if (token !== loadToken) return;
      reportError(err);
    }
  }

  viewer.addEventListener('load', () => {
    hasLoadedOnce = true;
    hideStatus();

    if (pendingCameraRestore) {
      const { orbit, target, fov } = pendingCameraRestore;
      pendingCameraRestore = null;
      if (orbit) viewer.cameraOrbit = orbit;
      if (target) viewer.cameraTarget = target;
      if (fov) viewer.fieldOfView = fov;
      if (typeof viewer.jumpCameraToGoal === 'function') {
        viewer.jumpCameraToGoal();
      }
    }

    if (pendingMetrics) {
      const metrics = pendingMetrics;
      pendingMetrics = null;
      postToSwift({
        type: 'loaded',
        format: metrics.format,
        sizeX: metrics.sizeX,
        sizeY: metrics.sizeY,
        sizeZ: metrics.sizeZ,
        unit: metrics.unit,
        triangles: metrics.triangles,
        volumeCm3: metrics.volumeCm3,
      });
      return;
    }

    let sizeX = 0;
    let sizeY = 0;
    let sizeZ = 0;
    if (typeof viewer.getDimensions === 'function') {
      const dims = viewer.getDimensions();
      if (dims) {
        sizeX = Number(dims.x) || 0;
        sizeY = Number(dims.y) || 0;
        sizeZ = Number(dims.z) || 0;
      }
    }

    postToSwift({
      type: 'loaded',
      format: currentFormat,
      sizeX,
      sizeY,
      sizeZ,
      unit: 'm',
      triangles: null,
      volumeCm3: null,
    });
  });

  viewer.addEventListener('error', (event) => {
    const detail = event?.detail?.message || event?.detail?.type || 'Unable to render 3D model';
    reportError(detail);
  });

  window.addEventListener('pagehide', revokeCurrentObjectUrl);

  window.programaModel = {
    reload(rev) {
      if (hasLoadedOnce) {
        const saved = {};
        if (typeof viewer.getCameraOrbit === 'function') {
          const o = viewer.getCameraOrbit();
          if (o) saved.orbit = `${o.theta}rad ${o.phi}rad ${o.radius}m`;
        }
        if (typeof viewer.getCameraTarget === 'function') {
          const t = viewer.getCameraTarget();
          if (t) saved.target = `${t.x}m ${t.y}m ${t.z}m`;
        }
        if (typeof viewer.getFieldOfView === 'function') {
          const fov = viewer.getFieldOfView();
          if (Number.isFinite(fov)) saved.fov = `${fov}deg`;
        }
        pendingCameraRestore = saved;
      }
      loadModel(currentFormat, rev);
    },

    setPreset(preset) {
      const key = String(preset || '').toLowerCase();
      const orbit = CAMERA_PRESETS[key];
      if (!orbit) return;
      if (key === 'reset') {
        viewer.cameraTarget = 'auto auto auto';
        viewer.fieldOfView = 'auto';
      }
      viewer.cameraOrbit = orbit;
    },

    setCameraPreset(preset) {
      this.setPreset(preset);
    },

    setGrid(enabled) {
      document.body.classList.toggle('show-grid', Boolean(enabled));
    },

    setExposure(value) {
      const num = Number(value);
      if (!Number.isFinite(num)) return;
      viewer.exposure = Math.min(1.6, Math.max(0.6, num));
    },

    captureSnapshot() {
      if (typeof viewer.toDataURL === 'function') {
        return viewer.toDataURL('image/png');
      }
      return null;
    },
  };

  loadModel(currentFormat, initialRev);
})();
